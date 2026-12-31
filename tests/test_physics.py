"""AC parity, Newton convergence and gradients against independent Julia states."""

import json
import subprocess
from pathlib import Path

import pytest
import torch

from canos_pst.grid import Grid
from canos_pst.powerflow import solve


def tensor(x):
    return torch.tensor(x, dtype=torch.float64).unsqueeze(0)


def complex_tensor(x):
    return torch.view_as_complex(tensor(x))


@pytest.fixture(scope="module")
def examples(tmp_path_factory):
    output = tmp_path_factory.mktemp("ac") / "states.json"
    subprocess.run(
        ["julia", "--project=julia", "julia/test/physics.jl", output], check=True
    )
    return json.loads(output.read_text())


def inputs(row):
    grid = Grid(
        Path("data/goc3/E1/D1") / row["path"],
        row["sites"],
        row["reference"],
        row["scale"],
    )
    v = complex_tensor(row["voltage"])
    power = complex_tensor(row["power"])
    net = grid.aggregate(torch.where(grid.producer, power, -power))
    demand = -power.imag
    lo, hi = [
        grid.aggregate(torch.where(grid.producer, tensor(row[k]), demand))
        for k in ("qmin", "qmax")
    ]
    return grid, v, net, (tensor(row["angles"]), net.real, v.abs(), lo, hi, v.angle())


@pytest.mark.parametrize("index", [0, 1])
def test_julia_parity(examples, index):
    row = examples[index]
    grid, v, net, args = inputs(row)
    a = args[0]
    for flow, key in zip(grid.flows(v, a), ("forward", "reverse")):
        torch.testing.assert_close(flow, complex_tensor(row[key]), atol=1e-10, rtol=0)
    torch.testing.assert_close(
        grid.overload(v, a), tensor(row["excess"]), atol=1e-10, rtol=0
    )
    torch.testing.assert_close(grid.injections(v, a), net, atol=1e-7, rtol=0)
    # Start all PQ voltages and non-reference angles slightly off solution.
    a, p, m, lo, hi, theta = args
    r = solve(grid, a, p, torch.where(lo == hi, m + 0.001, m), lo, hi, theta * 0.99)
    assert r.converged.all()
    torch.testing.assert_close(r.voltage, v, atol=2e-6, rtol=0)


def test_gradients(examples):
    grid, _v, _net, args = inputs(examples[0])
    a, p, m, lo, hi, theta = args
    # Keep this central difference away from switches.
    pv = lo < hi
    lo, hi = torch.where(pv, lo - 1, lo), torch.where(pv, hi + 1, hi)

    def f(z):
        r = solve(grid, z[:, :2], p, m + z[:, 2:] * pv, lo, hi, theta, tol=1e-11)
        assert r.converged.all() and not r.switched.any()
        return torch.view_as_real(r.voltage)

    z = torch.cat([a, a[:, :1] * 0], dim=1).requires_grad_()
    assert torch.autograd.gradcheck(f, (z,), eps=1e-5, atol=2e-5, rtol=1e-4)


def test_switch_and_fallback(examples):
    grid, _v, net, args = inputs(examples[0])
    a, p, m, lo, hi, theta = args
    pv = lo < hi
    lo, hi = torch.where(pv, lo - 1, lo), torch.where(pv, hi + 1, hi)
    bus = next(i for i in range(grid.n) if pv[0, i] and i != grid.ref)
    hi[0, bus] = net.imag[0, bus] - 0.001
    r = solve(grid, a, p, m, lo, hi, theta)
    assert r.converged.all() and r.switched[0, bus]
    torch.testing.assert_close(
        grid.injections(r.voltage, a).imag[:, bus], hi[:, bus], atol=1e-8, rtol=0
    )
    start = (theta + 0.01).requires_grad_()
    failed = solve(grid, a, p, m, lo, hi, start, steps=0)
    assert not failed.converged.any()
    torch.testing.assert_close(failed.voltage, torch.polar(m, start))
    failed.voltage.imag.sum().backward()
    assert start.grad.isfinite().all() and start.grad.abs().max() > 0


def test_mixed_batch(examples):
    grid, _, _, args = inputs(examples[0])
    a, p, m, lo, hi, t = args
    a, p, m, lo, hi, t = (x.repeat(2, 1) for x in (a, p, m, lo, hi, t))
    t[1, 0] += 0.1
    a.requires_grad_()
    r = solve(grid, a, p, m, lo, hi, t, tol=1e-6, steps=0)
    assert r.converged.tolist() == [True, False]
    torch.testing.assert_close(r.voltage[1], torch.polar(m[1], t[1]))
    r.voltage.imag.sum().backward()
    assert a.grad[0].abs().max() > 0 and a.grad[1].abs().max() == 0


@pytest.mark.parametrize("upper", [True, False])
def test_gradient_with_binding_q(examples, upper):
    grid, _, net, args = inputs(examples[0])
    a, p, m, lo, hi, t = args
    pv = lo < hi
    lo, hi = torch.where(pv, lo - 1, lo), torch.where(pv, hi + 1, hi)
    bus = next(i for i in range(grid.n) if pv[0, i] and i != grid.ref)
    pq = next(i for i in range(grid.n) if not pv[0, i] and i != grid.ref)
    if upper:
        hi[0, bus] = net.imag[0, bus] - 0.01
    else:
        lo[0, bus] = net.imag[0, bus] + 0.01

    def f(x, perturb):
        active, low, high = p.clone(), lo.clone(), hi.clone()
        active[0, pq] += perturb[0]
        low[0, pq] += perturb[1]
        high[0, pq] += perturb[1]
        bound = high if upper else low
        bound[0, bus] += perturb[2]
        r = solve(grid, x, active, m, low, high, t, tol=1e-11)
        assert r.converged.all() and r.switched[0, bus]
        return torch.view_as_real(r.voltage)

    delta = torch.zeros(3, dtype=a.dtype, requires_grad=True)
    assert torch.autograd.gradcheck(
        f, (a.requires_grad_(), delta), eps=1e-5, atol=2e-5, rtol=1e-4
    )


@pytest.mark.parametrize("offset", [-0.005, 0.005])
def test_reversible_limits(examples, offset):
    grid, _, net, (a, p, m, lo, hi, t) = inputs(examples[0])
    # Tight Q ranges and alternating targets make nearby controllers interact.
    pv = lo < hi
    lo = torch.where(pv, net.imag - 0.05, lo)
    hi = torch.where(pv, net.imag + 0.05, hi)
    m = m + offset * pv * torch.arange(grid.n).remainder(2)

    def wrong_side(result):
        assert result.converged.all()
        q = grid.injections(result.voltage, a).imag
        assert ((lo - 1e-8 <= q) & (q <= hi + 1e-8)).all()
        above = result.voltage.abs() - m
        upper = (q - hi).abs() < (q - lo).abs()
        return result.switched & (torch.where(upper, above, -above) > 1e-8)

    assert wrong_side(solve(grid, a, p, m, lo, hi, t)).any()
    r = solve(grid, a, p, m, lo, hi, t, reversible=True)
    assert not wrong_side(r).any()
    free = pv & ~r.switched
    assert free.any() and not r.switched[~pv].any()
    torch.testing.assert_close(r.voltage.abs()[free], m[free], atol=1e-8, rtol=0)
