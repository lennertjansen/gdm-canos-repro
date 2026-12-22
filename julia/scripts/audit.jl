include("../src/GOC3.jl")
using .GOC3
using Printf

# Table I raw equipment counts and Table IV critical utilization.
const REFERENCE = Dict(
    37 => (43, 14, 8, 26, 0.079),
    617 => (723, 130, 94, 405, 0.104),
    1576 => (2230, 144, 615, 1450, 0.010),
)

function audit(path, root)
    grid = read_scenario(path)
    c = equipment_counts(grid)
    ref = REFERENCE[c.buses]
    state = initial_state(grid)
    matches = (c.lines, c.transformers, c.generators, c.loads) == ref[1:4]
    @printf("%-41s %3d %4d %4d %4d %4d %4d %-8s %.6f %.6f %.3f %9.4g\n",
            relpath(path, root), grid.periods, c.buses, c.lines, c.transformers,
            c.generators, c.loads, matches ? "match" : "differs",
            state.lines, state.transformers, ref[5], maximum(abs, state.mismatch))
end

root = normpath(joinpath(@__DIR__, "../../data/goc3"))
isdir(root) || error("Run python3 scripts/fetch_goc3.py first")
println("Scenario                                    T  Bus Line  Xfr  Gen Load Table I  AC peak  Xfr peak Paper Max |ΔS|")
for (dir, _, files) in walkdir(root), file in files
    occursin(r"^scenario_\d+\.json$", file) && audit(joinpath(dir, file), root)
end
