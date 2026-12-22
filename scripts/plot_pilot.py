"""Compare the 37-bus pilot with digitized CANOS-PST Fig. 2 curves."""

import json
from pathlib import Path

import matplotlib.pyplot as plt
import pymupdf


def reference_curves():
    # Tick centers in PDF points on page 6 of the repository version.
    with pymupdf.open("papers/CANOS-PST.pdf") as pdf:
        paths = pdf[5].get_drawings()
    curves = {}
    for path in paths:
        if len(path["items"]) < 1000 or abs(path["rect"].x0 - 83.996) > 0.01:
            continue
        red, green, blue = path["color"]
        if blue > 0.6:
            continue  # Learned model and its seed envelope.
        key = "rounded" if red > 0.8 else "fixed" if green > 0.6 else "initial"
        points = [segment[-1] for segment in path["items"]]
        x = [(p.x - 83.996) / 44.249 for p in points]
        y = [(177.338 - p.y) / 105.497 for p in points]
        curves[key] = x, y
    return curves


def main():
    source = Path("data/pilot-20000-100.jsonl")
    rows = [json.loads(line) for line in source.read_text().splitlines()]
    shared = [r for r in rows if r.get("fixed") and r.get("rounded")]
    paper = reference_curves()
    fig, axes = plt.subplots(1, 3, figsize=(11, 3.7), sharey=True, layout="constrained")
    for ax, key, name in zip(axes, ("initial", "fixed", "rounded"),
                             ("Initial congestion", "Fixed-PSTs", "Relax-then-Round")):
        values = sorted(r[key]["total"] for r in shared)
        ax.plot(*paper[key], color="#b74919", lw=2, label="Paper (digitized)")
        ax.ecdf(values, color="#056281", lw=2, label=f"D1 pilot (n={len(shared)})")
        ax.set(title=name, xlabel="Total overload (pu)", xlim=(0, 3.1), ylim=(0, 1.02))
        ax.grid(alpha=0.2)
        ax.spines[["top", "right"]].set_visible(False)
    axes[0].set_ylabel("Fraction of scenarios at or below threshold")
    axes[2].legend(loc="lower right", frameon=False)
    fig.suptitle("37-bus congestion  /  CANOS-PST Figure 2 comparison", fontweight="bold")
    fig.savefig("data/pilot-ecdf.png", dpi=160)


if __name__ == "__main__":
    main()
