# Fixed placement, single-period 617-bus pilot. All seeds are exploratory.
include("replay.jl")
using .GOC3, .Dispatch, JuMP, Random

const SOURCE = "data/goc3/E1/D1/C3E1N00600D1/scenario_130.json"
const SITES = ["xfr_011", "xfr_019", "xfr_038", "xfr_044", "xfr_048", "xfr_064"]
const SLACKS = ("sd_017", "sd_018", "sd_019")

function attempt617(grid, reference, seed)
    rng = Xoshiro(seed)
    (; points, caps, period) = perturb(rng, grid; slacks=SLACKS)
    shifts = Dict(id => (rand(rng) < 0.8 ? 0.0 : TAP*rand(rng,-16:16)) for id in SITES)
    g = control_grid(grid, shifts)
    # Retain the source power factor even when a donor period changes P.
    loads = findall(d -> !d.producer, g.devices)
    ratio(i) = imag(g.devices[i].power) / real(g.devices[i].power)
    for i in loads
        hi = abs(ratio(i)) * points[i].pmax
        points[i] = merge(points[i], (; qmin=-hi, qmax=hi))
    end
    (; model, vm, va, p, q) = Dispatch.variables(g, points; reference)
    cost = Dispatch.market_cost(model, g.devices, points, p)
    overload = Dispatch.ac_constraints(model, g, vm, va, p, q; caps)
    for i in loads
        @constraint(model, q[i] == ratio(i)*p[i])
    end
    @objective(model, Min, cost + 10*overload)
    optimize!(model)
    info = (; seed, period, shifts)
    is_solved_and_feasible(model) || return (; info..., rejected="market",
                                             status=string(termination_status(model)))
    result = (; voltage=value.(vm).*cis.(value.(va)), power=complex.(value.(p),value.(q)))
    maximum(abs, diagnose(g, result.voltage, result.power).mismatch) <= 1e-6 ||
        error("Market imbalance for seed $seed")
    initial = metrics(g, result)
    initial.count >= 5 || return (; info..., rejected="uncongested", initial)
    case = (; grid=g, shifts, points, result, initial)
    return (; info..., compare(case; single=false, slacks=SLACKS)...)
end

function replay617(mode, dir)
    seeds = mode == "smoke" ? [71001,71002,71003,71004,71028] :
            mode == "pilot" ? (71001:71588) : error("Expected smoke or pilot")
    manifest = provenance((; mode, seeds=collect(seeds), sites=SITES, slacks=SLACKS);
                          inputs=[SOURCE, "julia/scripts/replay617.jl"])
    grid = control_grid(read_scenario(joinpath(@__DIR__, "../..", SOURCE)), Dict();
                        scale=0.104*0.8)
    reference = only(i for (i,b) in enumerate(grid.buses) if b.uid == "bus_509")
    @assert Set(d.uid for d in grid.devices if d.bus == reference && d.producer) == Set(SLACKS)
    run_replay(seed -> attempt617(grid, reference, seed), dir, seeds, manifest)
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 2 || error("Usage: replay617.jl smoke|pilot DIRECTORY")
    replay617(ARGS...)
end
