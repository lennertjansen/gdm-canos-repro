module Scenarios

using Random
using ..GOC3, ..Dispatch

export sample37, perturb, TAP, SLACK, grid37

const TAP = 0.3/16
const SLACK = "sd_04"  # Largest initial active capacity in the 37-bus case.
grid37() = read_scenario(joinpath(@__DIR__, "../../data/goc3/E1/D1/C3E1N00037D1/scenario_114.json"))

function generator(rng, d, t; slacks=(SLACK,))
    p = d.profile
    a = Dispatch.operating_point(d, t)
    if d.uid ∉ slacks && p["on_status_lb"][t] < p["on_status_ub"][t] && rand(rng) < 0.2
        state = rand(rng, (:on, :off, :starting, :stopping))
        # Static approximation to transition periods, with no ramp history.
        factor = state == :on ? 1.0 : state == :off ? 0.0 : 0.5
        a = merge(a, (; pmin=factor*p["p_lb"][t], pmax=factor*p["p_ub"][t],
                       qmin=factor*p["q_lb"][t], qmax=factor*p["q_ub"][t]))
    end
    renewable = all(c -> all(b -> iszero(first(b)), c), p["cost"]) &&
                !allequal(p["p_ub"])
    if renewable
        lo = a.pmin - rand(rng)*(a.pmin - minimum(p["p_lb"]))
        hi = a.pmax + rand(rng)*(maximum(p["p_ub"]) - a.pmax)
        return merge(a, (; pmin=lo, pmax=hi, blocks=[[0.0,hi]]))
    end
    scale = 0.85 + 0.3rand(rng)
    return merge(a, (; blocks=[[price*scale,width] for (price,width) in a.blocks]))
end

function demand(rng, d, t, scale)
    a = Dispatch.operating_point(d,t)
    # GOC3 lists marginal benefits low to high. Consume highest value first.
    blocks = sort(a.blocks; by=first, rev=true)
    last_price = Inf
    jittered = map(blocks) do block
        last_price = min(last_price, block[1]*(0.7 + 0.6rand(rng)))
        [last_price, block[2]*scale]
    end
    return merge(a, (; pmin=a.pmin*scale, pmax=a.pmax*scale, blocks=jittered))
end

function perturb(rng, grid; slacks=(SLACK,))
    t = rand(rng, 1:grid.periods)
    n = count(d -> !d.producer, grid.devices)
    weights = randexp(rng,n)  # Normalized exponential samples give Dirichlet(1).
    weights .*= n*(1 + 0.5rand(rng))/sum(weights)
    points = map(grid.devices) do d
        d.producer ? generator(rng,d,t; slacks) : demand(rng,d,rand(rng,1:grid.periods),pop!(weights))
    end
    caps = 1.4 .+ 0.1rand(rng,length(grid.lines))
    return (; points, caps, period=t)
end

"""Each attempt has its own seed, independent of rejection and execution order."""
function sample37(grid, seed, placement; penalty=100.0, accounting=:max)
    rng = Xoshiro(seed)
    (; points, caps, period) = perturb(rng, grid)
    shifts = Dict(id => (rand(rng) < 0.8 ? 0.0 : TAP*rand(rng,-16:16)) for id in placement)
    scaled = control_grid(grid, shifts; scale=0.079*0.8)
    result = try
        market_dispatch(scaled, points; caps, penalty, accounting)
    catch e
        e isa ErrorException && startswith(e.msg,"Dispatch failed:") || rethrow()
        return :solver_failure
    end
    maximum(abs,diagnose(scaled,result.voltage,result.power).mismatch) <= 1e-6 ||
        return :imbalance
    initial = metrics(scaled,result; accounting)
    initial.count >= 1 || return :uncongested
    return (; grid=scaled, seed, shifts, points, caps, period, result, initial)
end

end
