# CANOS-PST reproduction

Work in progress. The current implementation identifies candidate GOC3 networks
and checks the supplied initial states.
The congestion dataset, baselines and learned solver are still pending.

## Run the reference checks

Use Python 3.11+ and Julia 1.12. The Python downloader uses the standard library.
Run from the repository root.

```sh
python3 scripts/fetch_goc3.py
julia --project=julia -e 'using Pkg; Pkg.instantiate()'
julia --project=julia julia/scripts/audit.jl
julia --project=julia julia/test/runtests.jl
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
