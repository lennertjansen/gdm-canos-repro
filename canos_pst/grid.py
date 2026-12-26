"""Static GOC3 network and differentiable, per-unit terminal powers."""

import json
from pathlib import Path

import torch


class Grid:
    """Source ordering throughout. Lines precede transformers. Angles in radians."""

    def __init__(self, path: Path, sites: list[str], reference: str, scale: float):
        network = json.loads(path.read_text())["network"]
        if network["dc_line"]:
            raise ValueError("DC lines require a separate injection model")
        buses = network["bus"]
        index = {b["uid"]: i for i, b in enumerate(buses)}
        self.n = len(buses)
        self.ref = index[reference]
        self.vmin = torch.tensor([b["vm_lb"] for b in buses], dtype=torch.float64)
        self.vmax = torch.tensor([b["vm_ub"] for b in buses], dtype=torch.float64)
        self.shunt = torch.zeros(self.n, dtype=torch.complex128)
        for s in network["shunt"]:
            self.shunt[index[s["bus"]]] += s["initial_status"]["step"] * complex(
                s["gs"], s["bs"]
            )
        self.devices = network["simple_dispatchable_device"]
        self.bus = torch.tensor([index[d["bus"]] for d in self.devices])
        self.producer = torch.tensor(
            [d["device_type"] == "producer" for d in self.devices]
        )
        lines = network["ac_line"]
        branches = lines + network["two_winding_transformer"]
        self.lines = len(lines)
        ids = {b["uid"]: i for i, b in enumerate(branches)}
        self.sites = torch.tensor([ids[s] for s in sites], dtype=torch.long)
        if len(set(sites)) != len(sites) or (self.sites < self.lines).any():
            raise ValueError("PSTs must be distinct transformers")
        self.fr = torch.tensor([index[b["fr_bus"]] for b in branches])
        self.to = torch.tensor([index[b["to_bus"]] for b in branches])
        self.rating = torch.tensor(
            [b["mva_ub_nom"] for b in branches], dtype=torch.float64
        )
        self.rating[: self.lines] *= scale
        state = [b["initial_status"] for b in branches]
        self.ratio = torch.tensor(
            [s.get("tm", 1.0) for s in state], dtype=torch.float64
        )
        if (self.ratio <= 0).any() or (self.rating <= 0).any():
            raise ValueError("Expected positive tap ratios and ratings")
        self.phase = torch.tensor(
            [s.get("ta", 0.0) for s in state], dtype=torch.float64
        )
        online = torch.tensor([s["on_status"] for s in state])
        self.series = online / torch.tensor(
            [complex(b["r"], b["x"]) for b in branches], dtype=torch.complex128
        )

        def diagonal(side):
            extra = [
                complex(b["g_" + side], b["b_" + side]) if b["additional_shunt"] else 0j
                for b in branches
            ]
            charge = [y + 0.5j * b["b"] for y, b in zip(extra, branches)]
            return self.series + online * torch.tensor(charge, dtype=torch.complex128)

        self.yf, self.yt = diagonal("fr"), diagonal("to")

    def taps(self, angles):
        phase = self.phase.expand(*angles.shape[:-1], -1).index_copy(
            -1, self.sites, angles
        )
        return torch.polar(self.ratio.expand_as(phase), phase)

    def flows(self, voltage, angles):
        """Complex power entering both terminals, with absolute PST angles."""
        a = voltage[..., self.fr] / self.taps(angles)
        b = voltage[..., self.to]
        return a * (self.yf * a - self.series * b).conj(), b * (
            self.yt * b - self.series * a
        ).conj()

    def injections(self, voltage, angles):
        sf, st = self.flows(voltage, angles)
        sh = voltage.abs().square() * self.shunt.conj()
        return sh.index_add(-1, self.fr, sf).index_add(-1, self.to, st)

    def overload(self, voltage, angles):
        a, b = self.flows(voltage, angles)
        excess = torch.maximum(a.abs(), b.abs()) - self.rating
        return excess[..., : self.lines].relu()

    def aggregate(self, values):
        """Sum device values by bus. Apply consumption signs before calling."""
        zeros = values.new_zeros((*values.shape[:-1], self.n))
        return zeros.index_add(-1, self.bus, values)
