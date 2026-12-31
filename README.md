# CANOS-PST reproduction

https://arxiv.org/pdf/2612.08029

The 37-bus pilot covers scenario generation, PST placement and numerical
baselines. The [617-bus replay](#617-bus-baseline-replay) uses a fixed placement.
The full dataset and learned solver are pending.

## End-to-end regression

Use this as the default sanity and regression check. Run from the repository
root with Python 3.11+, Julia 1.12 and uv on PATH.

```sh
python3 tests/test_pipeline.py
```

The test runs the production commands in a temporary directory. It verifies
and extracts the Event 1 archive, audits both primary grids, scores all 91
placements, runs the 500-case pilot and three 100-case sensitivity runs,
checks a fixed-seed replay against the pilot and Experiments A/B,
replays five 617-bus attempts and renders the 37-bus Figure 2 comparison.
It reuses a cached archive when available and leaves existing pilot results untouched.

For the 37-bus pilot and sensitivity runs, the test allows 0.01 pu drift
in mean total overload and requires at least 95% shared convergence per run.
The 617-bus smoke test expects two shared successes in three accepted cases
and allows 0.0001 pu drift in overload. Review changes in the underlying
scenarios and solver behavior before updating targets. Agreement with the
paper is a separate evaluation.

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

### Fixed-attempt replay

After fetching the inputs and instantiating Julia, run from the repository root.

```sh
julia --project=julia julia/scripts/replay.jl julia/config/pilot.toml data/replay
```

This runs all 616 seeds from 20001 through 20616 on D1 with the pilot PST pair.
Each seed has a JSON checkpoint containing a rejection reason or the initial
state metrics and baseline metrics. A null stage indicates no solution was
returned. The summary counts all attempts and computes stage means on cases
where Fixed-PSTs and two-stage rounding both solved. PF means use the subset
with a successful power flow. Empty subsets have no stage entry.

Use one writer per run directory. Repeat the command to resume. The runner
checks the normalized configuration, Julia version and SHA-256 hashes of the
scenario, solver sources, runner and project files before reusing checkpoints.
A missing seed is recomputed. A damaged checkpoint stops the run. Preserve it
for inspection and move it outside the directory before resuming.

For a separate run, copy the TOML file, set the first seed, attempt count,
positive thermal penalty and accounting (`max` or `sum` for both objective
and evaluation), and supply a fresh directory under `data/`. Compare rejection
counts as well as shared outcomes. Identical seeds alone do not guarantee
identical random draws if sampling code changes.

### 37-bus D1 pilot

Run from the project root after downloading the data. These commands replace
the local pilot logs and figure under `data/`.

```sh
julia --project=julia julia/scripts/pilot.jl
uv run --no-project --with 'matplotlib>=3.8' --with pymupdf python scripts/plot_pilot.py
```

Use the pair xfr_02 and xfr_12 selected on separate placement seeds.
The 500 accepted cases start at seed 20001. Of 616 attempts, 116 had
no overloaded lines. Fixed-PSTs and relaxed optimization solved all 500.
The second optimization after rounding solved 485 (97%). Report means on
those 485 for all methods. The paper reports at least 99.9% baseline convergence.

| Method | Pilot OLttl | Paper OLttl | Pilot LLmax | Paper LLmax | Pilot NOL | Paper NOL |
|---|---:|---:|---:|---:|---:|---:|
| Initial | 0.481 | 1.01 | 123.7% | 135.0% | 1.63 | 3.58 |
| Fixed-PSTs | 0.458 | 0.96 | 124.0% | 136.6% | 1.59 | 3.54 |
| Relax-then-Round | 0.166 | 0.67 | 110.3% | 129.2% | 0.85 | 3.04 |

The pilot has milder congestion. Among the 500 initial states, 22 different
lines overloaded, but acl_13 overloaded in 462. After two-stage rounding
227 of 485 cases had less than 1e-6 pu total overload. The companion plot
compares the shared sample with approximate curves digitized directly from
Figure 2 of the local paper. The integrated paper curves recover Table II
means within 0.004 pu.

Sensitivity runs use seeds starting at 30001. Each stops at 100 accepted
cases. Rejection changes the sample across penalties.

| Penalty | Attempts | Shared | Initial OLttl | Fixed OLttl | Rounded OLttl |
|---:|---:|---:|---:|---:|---:|
| 10 | 107 | 98 | 0.501 | 0.484 | 0.148 |
| 100 | 116 | 99 | 0.467 | 0.452 | 0.151 |
| 1000 | 148 | 99 | 0.389 | 0.382 | 0.099 |

Restricting all three runs to the same 74 seeds with converged numerical
baselines gives initial overloads of 0.612, 0.545 and 0.406 pu respectively.
Retain the default 100 pending investigation of dispatch and congestion
accounting. These are exploratory results on generated scenarios.

### Experiment A: branch-end overload accounting

Run `julia --project=julia julia/scripts/experiment_a.jl` from the repository
root to compare max-of-ends (`:max`, frozen default) against sum-of-ends
(`:sum`) both as a metric-only re-evaluation and inside the dispatch and
baseline optimization objectives on the 500-case 37-bus D1 pilot (seeds 20001+).

| Mode | Shared | Initial OLttl | Fixed OLttl | Rounded OLttl | Initial LLmax | Initial NOL (lines / terminals) |
|---|---:|---:|---:|---:|---:|---:|
| Obj `:max`, Eval `:max` (frozen) | 485 | 0.481 | 0.458 | 0.166 | 123.7% | 1.63 / 3.16 |
| Obj `:max`, Eval `:sum` (re-eval) | 485 | 0.915 | 0.869 | 0.303 | 123.7% | 1.63 / 3.16 |
| Obj `:sum`, Eval `:sum` (directional) | 482 | 0.824 | 0.783 | 0.275 | 121.7% | 1.62 / 3.02 |
| Paper Table II | ≥99.9% | 1.01 | 0.96 | 0.67 | 135.0% | 3.58 |

Branch-end accounting alone does not explain the gap: peak loading remains
121.7–123.7% vs 135.0%, residual rounded overload remains 0.275–0.303 vs 0.67,
and directional penalties further suppress physical congestion.

### Experiment B: operating state diagnostics

Run `julia --project=julia julia/scripts/experiment_b.jl` from the repository
root to instrument the frozen 500-case 37-bus D1 pilot (`data/experiment-b-diagnostics.json`).

Key diagnostics on the 500 accepted initial states:

- **Demand curtailment:** 98.0% of scenarios curtail active demand (mean served
  ratio 83.4%, 7.57 of 9.20 pu available); 70.6% of load instances are interior.
- **Reactive demand:** 100% of load instances permit `Q < 0`; 22.7% actively
  inject reactive power, 53.4% hit `qmax`, 6.8% hit `qmin`, and 39.7% are interior.
- **Slack saturation & failures:** slack generator `sd_04` sits at `pmax` in
  93.2% of scenarios (mean headroom 0.099 pu, min 0.0). All 15 second-stage
  baseline failures are `LOCALLY_INFEASIBLE` (14) or `ITERATION_LIMIT` (1).
- **Congestion concentration:** `acl_13` (`bus_07 -> bus_08`) accounts for
  92.4% of scenarios, 61.7% of total overload magnitude, and 57.0% of overload
  occurrences (top 3 lines: 78.8%, `HHI_mag = 0.404`, 130 thermal-cap hits).
  Transformers stay below 11.8% of nominal rating.

## 617-bus baseline replay

After fetching the inputs and instantiating Julia, run from the repository root.
Use one writer per directory. Rerun the same command to resume. As for 37 buses,
a changed source file or environment fingerprint requires a fresh directory.

```sh
julia --project=julia julia/scripts/replay617.jl smoke data/smoke617
julia --project=julia julia/scripts/replay617.jl pilot data/pilot617
```

The smoke run includes market rejection, insufficient congestion, two solved
cases and one failure after rounding. The longer run replays attempts 71001
through 71588 in order, including rejections. Each checkpoint records one
attempt. A missing numerical result is stored as null. Single-stage power
flow is disabled throughout. Check the intersection and failed seed IDs in
`summary.json` before comparing means. Reserve these seeds for exploration.

### Assumptions

- Event 1 D1 scenario 130, initial shunt steps, physical AC lines counted once
  at the larger terminal excess. Scale ratings by 0.104 × 0.8. Cap market
  loading at 140-150% of each scaled rating, with overload penalty 10.
  Require five overloaded lines.
- Keep each load's source Q/P during market clearing. Hold served P and Q
  and non-slack real generation fixed during control. Three generators
  (sd_017, sd_018, sd_019) at bus_509 share the reference angle and
  balance real power. This bus has the largest aggregate peak generation
  capacity. The generators are exempt from commitment perturbation.
- Fixed placement xfr_011, xfr_019, xfr_038, xfr_044, xfr_048, xfr_064.
  Selected before evaluation by lowest mean continuous residual across
  100 random six-site assignments on 16 common zero-tap market draws
  (70001-70016). Replay uses these IDs directly. Each starts at zero
  with probability 0.8, otherwise uniformly among all 33 positions.
  Exact placement, slack IDs and market conventions remain unconfirmed.

### Exploratory Table II comparison

Original run with Julia 1.12.7. Of 588 attempts, 73 failed market clearing
and 15 missed the congestion threshold. Fixed and continuous control solved
all 500 accepted cases. Rounded control solved 368 (73.6% versus at least
99.9% in the paper). The table uses those 368 for all three pilot rows.
Total overload is in pu. Uncertainty is one standard error of the mean.

| Method | Paper total | Pilot total | Pilot peak | Pilot lines |
|---|---:|---:|---:|---:|
| Initial | 4.18 | 4.603 ± 0.080 | 144.2% | 9.95 |
| Fixed-PSTs | 3.65 | 4.486 ± 0.082 | 144.9% | 9.82 |
| Relax-then-Round | 3.04 | 3.596 ± 0.072 | 138.8% | 8.37 |

Selection matters. Continuous tap control reduced overload beyond Fixed-PSTs
by 0.916 pu on rounded successes and 0.376 pu on failures. The intersection
overrepresents cases with greater relief. These are pilot results only.

## Differentiable AC power flow

The CPU reference implementation in `canos_pst/` uses PyTorch and SciPy in
double precision. Fetch both grids and instantiate Julia as above. Run the
cross-language checks from the repository root with uv and Julia on PATH.

```sh
uv run --frozen --python 3.12 python -m pytest tests/test_physics.py
```

`Grid` reads GOC3 bus and device order, initial shunt positions and branch
parameters. Terminal powers are positive into each branch. Pass absolute
PST angles in radians, ordered by the supplied transformer IDs. Apply the
rating scale to lines only. Transformer flows remain available separately.

`powerflow.solve` takes a batch of real net injections, voltage magnitudes,
net reactive bounds and initial angles. Subtract demand when aggregating
device powers and bounds by bus. Equal reactive bounds define fixed-Q buses.
For voltage-controlled buses, the solver switches to fixed Q at a violated
limit and retains the switch by default. Set `reversible=True` to reconsider
these limits after each converged Newton solve. At maximum Q, a voltage above
the setpoint releases the limit. At minimum Q, a voltage below the setpoint
releases it. Both checks use `tol` in pu. Equal bounds always remain fixed.
Switching can cycle or require extra iterations within the same `steps`
budget. This is a modelling choice. The paper leaves the release rule open.
The reference angle is zero.
Read the resulting slack P and aggregate bus Q via `Grid.injections`.
Device allocation, slack P bounds and voltage violations require separate
checks. A converged power flow can still violate these operating limits.

The sparse Newton solver factors each case separately. Backpropagation
uses an implicit adjoint at the final fixed set of binding constraints.
Only first derivatives are supported. A failed case returns the supplied
warm start and a false convergence flag. Include its imbalance in training
and mask it out of power flow regression. The tests use JuMP operating
points on both grids, perturbed starts, mixed outcomes and finite differences
with and without a binding reactive limit.
