"""Float64 CPU power flow with a sparse Newton solve and implicit first derivatives."""

from dataclasses import dataclass

import numpy as np
import scipy.sparse as sp
import torch
from scipy.sparse.linalg import splu

from .grid import Grid


def admittance(grid, angles):
    tap = grid.taps(angles.detach()).numpy()
    f, t = grid.fr.numpy(), grid.to.numpy()
    y = grid.series.numpy()
    vals = np.concatenate(
        (grid.yf.numpy() / np.abs(tap) ** 2, -y / tap.conj(), -y / tap, grid.yt.numpy())
    )
    buses = (np.concatenate((f, f, t, t)), np.concatenate((f, t, f, t)))
    return sp.csc_matrix((vals, buses), shape=(grid.n, grid.n)) + sp.diags(
        grid.shunt.numpy()
    )


def jacobian(y, voltage, injection, ref, pq):
    """Rows P (reference angle instead at ref), Q (log magnitude instead at PV)."""
    coupled = sp.diags(voltage) @ y.conjugate() @ sp.diags(voltage.conj())
    diag = sp.diags(injection)
    theta = 1j * (diag - coupled)
    mag = diag + coupled
    j = sp.bmat([[theta.real, mag.real], [theta.imag, mag.imag]], format="csr")
    fixed = np.r_[ref, len(pq) + np.flatnonzero(~pq)]
    mask = np.ones(j.shape[0])
    mask[fixed] = 0.0
    return (sp.diags(mask) @ j + sp.diags(1 - mask)).tocsc()


def _newton(grid, angles, power, vm, qmin, qmax, va, tol, steps, reversible):
    y = admittance(grid, angles)
    ref = grid.ref
    theta = va.copy()
    theta[ref] = 0.0
    mag = np.log(vm)
    lower = qmin == qmax
    upper = np.zeros_like(lower)
    target = qmin.copy()
    for iteration in range(steps + 1):
        v = np.exp(mag + 1j * theta)
        s = v * (y @ v).conj()
        pq = lower | upper
        residual = np.r_[
            s.real - power, np.where(pq, s.imag - target, mag - np.log(vm))
        ]
        residual[ref] = theta[ref]
        if not np.isfinite(residual).all():
            return None
        done = np.max(np.abs(residual)) <= tol
        if done:
            lo = ~pq & (s.imag < qmin - tol)
            hi = ~pq & (s.imag > qmax + tol)
            if reversible:
                # Release limits when voltage control would move Q into range.
                vm_now = np.abs(v)
                release = (lower & (qmin < qmax) & (vm_now < vm - tol)) | (
                    upper & (vm_now > vm + tol)
                )
                lower[release] = upper[release] = False
                target[release] = qmin[release]
            if np.any(lo | hi) or (reversible and release.any()):
                lower |= lo
                upper |= hi
                target[hi] = qmax[hi]
                continue
        try:
            factor = splu(jacobian(y, v, s, ref, pq))
        except RuntimeError:
            return None
        if done:
            return theta, mag, lower, upper, factor, iteration
        if iteration == steps:
            break
        step = factor.solve(residual)
        if not np.all(np.isfinite(step)):
            return None
        # Dampen large Newton steps near a poor warm start.
        da, du = np.split(step, 2)
        scale = max(1.0, np.max(abs(da)) / 0.5, np.max(abs(du)) / 0.2)
        theta -= da / scale
        mag -= du / scale
    return None


class _Implicit(torch.autograd.Function):
    @staticmethod
    def forward(ctx, solution, residual, factor):
        ctx.factor = factor
        return solution

    @staticmethod
    @torch.autograd.function.once_differentiable
    def backward(ctx, grad):
        adjoint = ctx.factor.solve(grad.detach().contiguous().numpy(), trans="T")
        return None, -torch.from_numpy(adjoint), None


@dataclass
class Result:
    voltage: torch.Tensor
    converged: torch.Tensor
    switched: torch.Tensor
    iterations: torch.Tensor


def solve(
    grid: Grid, angles, p, vm, qmin, qmax, va, *, tol=1e-9, steps=40, reversible=False
):
    """Solve a batch on one topology. Inputs [batch,buses] except angles [batch,PSTs].

    p and Q bounds are net bus injections including signed demand. Equal Q
    bounds designate PQ buses. vm sets PV voltages and seeds PQ magnitudes.
    va seeds angles relative to the reference. Slack P is a solved output,
    accessible through grid.injections. Check dispatch limits separately.
    With reversible=True, release binding Q limits inconsistent with vm.
    On nonconvergence return the raw warm start for imbalance training.
    """
    if (
        p.ndim != 2
        or p.shape[1] != grid.n
        or p.shape[0] == 0
        or angles.shape != (len(p), len(grid.sites))
    ):
        raise ValueError("Expected nonempty batched inputs on this grid")
    bus = (p, vm, qmin, qmax, va)
    if any(x.shape != p.shape for x in bus):
        raise ValueError("Inconsistent bus shapes")
    if any(
        x.dtype != torch.float64
        or x.device.type != "cpu"
        or not torch.isfinite(x).all()
        for x in (*bus, angles)
    ):
        raise ValueError("Expected finite CPU float64 inputs")
    if (
        (vm <= 0).any()
        or (qmin > qmax).any()
        or not np.isfinite(tol)
        or tol <= 0
        or steps < 0
    ):
        raise ValueError("Invalid voltage, reactive bounds or solver settings")
    results = []
    for a, active, m, lo, hi, theta in zip(angles, *bus):
        state = _newton(
            grid,
            a,
            *(x.detach().numpy() for x in (active, m, lo, hi, theta)),
            tol,
            steps,
            reversible,
        )
        if state is None:
            results.append(
                (
                    torch.polar(m, theta),
                    False,
                    torch.zeros_like(m, dtype=torch.bool),
                    -1,
                )
            )
            continue
        t, u, lower, upper, factor, it = state
        t, u = torch.from_numpy(t), torch.from_numpy(u)
        pq = torch.from_numpy(lower | upper)
        q = torch.where(torch.from_numpy(upper), hi, lo)
        s = grid.injections(torch.polar(u.exp(), t), a)
        dp = s.real - active
        dp[grid.ref] = 0.0
        dq = torch.where(pq, s.imag - q, u - m.log())
        z = _Implicit.apply(torch.cat((t, u)), torch.cat((dp, dq)), factor)
        angle, log_magnitude = z.chunk(2)
        results.append(
            (torch.polar(log_magnitude.exp(), angle), True, pq & (hi > lo), it)
        )
    voltage, ok, switched, iterations = zip(*results)
    return Result(
        torch.stack(voltage),
        torch.tensor(ok),
        torch.stack(switched),
        torch.tensor(iterations),
    )
