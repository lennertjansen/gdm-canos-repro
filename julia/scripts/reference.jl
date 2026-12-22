include("../src/GOC3.jl")
include("../src/Dispatch.jl")
using .GOC3, .Dispatch
using Printf

function run_case(path, all_periods)
    grid = read_scenario(path)
    for period in 1:(all_periods ? grid.periods : 1)
        result = reference_dispatch(grid, period)
        check = diagnose(grid, result.voltage, result.power)
        @printf("%s period %d %s  AC %.6f  Xfr %.6f  max |ΔS| %.3g pu\n",
                basename(dirname(path)), period, result.status,
                check.lines, check.transformers, maximum(abs, check.mismatch))
    end
end

function main(args)
    all_periods = "--all" in args
    cases = filter(!=("--all"), args)
    isempty(cases) && push!(cases, "37")
    root = joinpath(@__DIR__, "../../data/goc3/E1")
    for grid in cases
        grid in ("37", "617") || error("Expected 37 or 617")
        label, scenario = grid == "37" ? ("00037", 114) : ("00600", 130)
        for d in 1:3
            path = joinpath(root, "D$d", "C3E1N$(label)D$d", "scenario_$scenario.json")
            run_case(path, all_periods)
        end
    end
end

main(ARGS)
