# CANOS-PST reproduction

Work in progress. The current implementation identifies candidate GOC3 networks
and solves unperturbed, single-period AC dispatch problems in JuMP and Ipopt.
The congestion dataset, baselines and learned solver are still pending.

## Run the reference checks

Use Python 3.11+ and Julia 1.12. The Python downloader uses the standard library.
Run from the repository root.

```sh
python3 scripts/fetch_goc3.py
julia --project=julia -e 'using Pkg; Pkg.instantiate()'
julia --project=julia julia/scripts/audit.jl
julia --project=julia julia/test/runtests.jl
julia --project=julia julia/scripts/reference.jl 37 617
julia --project=julia julia/scripts/reference.jl 37 --all
```

The downloader verifies the SHA-256 of the Event 1 archive from
[OEDI submission 5997](https://data.openei.org/submissions/5997) and extracts
only the candidate scenario files. Add `--stretch` to the download command
to include the 1576-bus candidates from Events 1 and 2. Raw archives and
extracted inputs stay under ignored `data/`.

## Interpreting the checks

The audit compares raw equipment counts to Table I and reports the initial
state's peak utilization for AC lines and transformers separately. Each peak
uses the larger apparent power across both terminals divided by the nominal
rating. The last column is the largest absolute complex bus power residual
in per unit. Initial states can have substantial residuals.

| Buses | GOC3 network | Scenario | Candidate divisions | Raw counts vs Table I |
|---:|---|---:|---|---|
| 37 | C3E1N00037 | 114 | D1, D2, D3 | Match |
| 617 | C3E1N00600 | 130 | D1, D2, D3 | Match |
| 1576 | C3E1N01576, C3E2N01576 | 111 | E1 D1-D3, E2 D2 | 2227 lines and 1449 loads vs 2230 and 1450 |

The reference script solves period 1 in each division by default. Use
`--all` for independent solves across every period. A separate complex
current calculation verifies the polar AC equations after each solve.

### Working assumptions

- Use the supplied per-unit data, initial shunt steps, branch statuses,
  transformer ratios and phase shifts. Preserve individual devices sharing a bus.
- Clamp each initial commitment to its period bounds. Skip ramping, reserves,
  startup and shutdown trajectories. Optimize active and reactive injections
  within the resulting device bounds.
- Minimize piecewise generation cost less served load benefit. Treat blocks
  as independently dispatchable quantities. Fixed commitment costs are constant.
- Use the first bus as angle reference. Intersect generator bus voltage limits
  with a 5% band around each initial voltage magnitude. Enforce nominal MVA
  limits at both branch ends.
- Compare the resulting utilization against Table IV. The paper's exact
  reference dispatch and division remain unresolved. These diagnostics use
  original ratings before any congestion scaling or perturbation.

## 37-bus pilot assumptions

Use Event 1 D1 provisionally. Scale AC line ratings by 0.079 times 0.8.
Keep transformer ratings unchanged. Penalize the larger terminal overload once
per line. Cap loading at 140-150% of the scaled rating. Count overloads above
1e-6 pu. The default penalty of 100 per pu is an assumption. Compare 10, 100
and 1000 on separate pilot seeds before freezing the generation settings.

Sample a common generator period and independent load donor periods. Scale
active demand bounds and block widths, retaining donor reactive limits.
Approximate starting and stopping units at half capacity. Treat sd_04 as slack
based on capacity. Draw initial taps independently, forcing zero with probability
0.8 and sampling uniformly from all 33 positions otherwise. These choices remain
provisional.

### Placement and controls

Run `julia --project=julia julia/scripts/placement.jl` from the repository root.
Use seeds 1-24 with zero initial angles. Rank all 91 pairs by mean overload
after continuous control on accepted cases. Exclude pairs with any failed
solve. Compare with 100 uniform draws with replacement from the same scores.

Fixed-PSTs keeps initial angles. Relax-then-Round optimizes continuous angles,
rounds to the nearest tap and optimizes again. Both fix served P and Q and
non-slack generator P. Generator voltage bands retain the original centers.
The optional single-stage variant uses an equality-only power flow after
rounding, switching generators at reactive limits to PQ. It allows slack P
and voltage excursions. This variant assumes one generator per generator bus.
