module Dispatch

using JuMP
import Ipopt
using ..GOC3

export reference_dispatch, market_dispatch, metrics, control_grid

# One period, fixed commitment, no intertemporal or reserve constraints.
function operating_point(d, t)
    p = d.profile
    online = clamp(d.parameters["initial_status"]["on_status"],
                   p["on_status_lb"][t], p["on_status_ub"][t])
    d.parameters["q_linear_cap"] == d.parameters["q_bound_cap"] == 0 ||
        error("Coupled reactive limits unsupported for $(d.uid)")
    return (; pmin=online*p["p_lb"][t], pmax=online*p["p_ub"][t],
            qmin=online*p["q_lb"][t], qmax=online*p["q_ub"][t],
            blocks=p["cost"][t])
end

# The sign makes the most valuable demand and cheapest generation clear first.
function market_cost(model, devices, points, p)
    cost = AffExpr(0.0)
    for (i, d) in enumerate(devices)
        point = points[i]
        point.pmax == 0 && continue
        blocks = point.blocks
        x = @variable(model, [j in eachindex(blocks)], lower_bound=0, upper_bound=blocks[j][2])
        @constraint(model, sum(x) == p[i])
        for j in eachindex(x)
            price = blocks[j][1]
            add_to_expression!(cost, d.producer ? price : -price, x[j])
        end
    end
    return cost
end

# Polar form of Eqs. 2-3, with voltages referred to the branch side of the tap.
function flow(y, shunt, vi, vj, delta)
    g, b = reim(y)
    p = real(y + shunt)*vi^2 - vi*vj*(g*cos(delta) + b*sin(delta))
    q = -imag(y + shunt)*vi^2 - vi*vj*(g*sin(delta) - b*cos(delta))
    return p, q
end

function ac_constraints(model, grid, vm, va, p, q; caps=nothing, shifts=Dict(), thermal=true, accounting=:max)
    accounting in (:max, :sum) || throw(ArgumentError("Invalid accounting: $accounting"))
    n = length(grid.lines)
    if !isnothing(caps)
        length(caps) == n && all(>=(1), caps) || throw(ArgumentError("Invalid caps"))
    end
    overload = if !thermal
        @variable(model, [1:0], lower_bound=0)
    elseif accounting == :max
        @variable(model, [1:n], lower_bound=0)
    else
        @variable(model, [1:n, 1:2], lower_bound=0)
    end
    buses = eachindex(grid.buses)
    pinj = [AffExpr(0.0) for _ in buses]
    qinj = [AffExpr(0.0) for _ in buses]
    for (i, d) in enumerate(grid.devices)
        sign = d.producer ? 1 : -1
        add_to_expression!(pinj[d.bus], sign, p[i])
        add_to_expression!(qinj[d.bus], sign, q[i])
    end
    outgoing = [Tuple{NonlinearExpr,NonlinearExpr}[] for _ in buses]
    for (k, b) in enumerate(Iterators.flatten((grid.lines, grid.transformers)))
        b.online || continue
        i, j = b.from, b.to
        vi, vj = vm[i]/abs(b.tap), vm[j]
        delta = va[i] - va[j] - get(shifts, b.uid, angle(b.tap))
        forward = flow(b.series, b.shunt_from, vi, vj, delta)
        reverse = flow(b.series, b.shunt_to, vj, vi, -delta)
        push!(outgoing[i], forward)
        push!(outgoing[j], reverse)
        thermal || continue
        if k <= n && accounting == :sum
            for (end_idx, (pf, qf)) in enumerate((forward, reverse))
                if !isnothing(caps)
                    set_upper_bound(overload[k, end_idx], (caps[k] - 1) * b.rating)
                end
                @constraint(model, pf^2 + qf^2 <= (b.rating + overload[k, end_idx])^2)
            end
        else
            limit = b.rating
            if k <= n
                if !isnothing(caps)
                    set_upper_bound(overload[k], (caps[k] - 1) * b.rating)
                end
                limit += overload[k]
            end
            for (pf, qf) in (forward, reverse)
                @constraint(model, pf^2 + qf^2 <= limit^2)
            end
        end
    end
    for i in buses
        gs, bs = reim(grid.shunt[i])
        @constraint(model, pinj[i] == gs*vm[i]^2 + sum(first, outgoing[i]; init=0.0))
        @constraint(model, qinj[i] == -bs*vm[i]^2 + sum(last, outgoing[i]; init=0.0))
    end
    return sum(overload; init=0.0)
end

"""Single-period dispatch hypothesis using nominal ratings and initial controls."""
function reference_dispatch(grid, period)
    1 <= period <= grid.periods || throw(ArgumentError("Invalid period $period"))
    points = [operating_point(d, period) for d in grid.devices]
    return market_dispatch(grid, points; caps=ones(length(grid.lines)))
end

"""Apply an absolute phase angle in radians per selected transformer."""
function control_grid(grid, shifts; scale=1.0)
    scale > 0 || throw(ArgumentError("Invalid rating scale"))
    all(k -> any(b -> b.uid == k, grid.transformers), keys(shifts)) ||
        throw(ArgumentError("Unknown transformer"))
    function update(b, tap, rating)
        Branch(b.uid, b.from, b.to, b.series, b.shunt_from, b.shunt_to, tap, rating, b.online)
    end
    lines = [update(b, b.tap, scale*b.rating) for b in grid.lines]
    transformers = map(grid.transformers) do b
        phi = get(shifts, b.uid, angle(b.tap))
        haskey(shifts, b.uid) && abs(phi) > 0.3 && throw(ArgumentError("Invalid phase"))
        update(b, abs(b.tap)*cis(phi), b.rating)
    end
    return (; grid..., lines, transformers)
end

function metrics(grid, result; tol=1e-6, accounting=:max)
    accounting in (:max, :sum) || throw(ArgumentError("Invalid accounting: $accounting"))
    v = result.voltage
    ends = map(grid.lines) do b
        sf, st = terminal_power(b, v[b.from], v[b.to])
        (max(0.0, abs(sf) - b.rating), max(0.0, abs(st) - b.rating))
    end
    excess = [accounting == :max ? max(ef, et) : ef + et for (ef, et) in ends]
    loading = maximum(max(ef, et) / b.rating for ((ef, et), b) in zip(ends, grid.lines))
    terminals = sum((ef > tol) + (et > tol) for (ef, et) in ends)
    violations = [max(0, b.vmin-abs(u), abs(u)-b.vmax) for (b,u) in zip(grid.buses,v)]
    return (; total=sum(excess), peak=100*(1+loading), count=count(>(tol), excess),
            terminals, vmax=maximum(violations), vmean=sum(violations)/length(v), excess)
end

function variables(grid, points; reference=1)
    model = Model(Ipopt.Optimizer)
    set_silent(model)
    set_attribute(model, "tol", 1e-8)
    set_attribute(model, "bound_relax_factor", 0.0)
    @variable(model, points[i].pmin <= p[i in eachindex(points)] <= points[i].pmax)
    @variable(model, points[i].qmin <= q[i in eachindex(points)] <= points[i].qmax)
    @variable(model, vm[eachindex(grid.buses)])
    @variable(model, va[eachindex(grid.buses)])
    # Angle reference only. All committed generators can participate in dispatch.
    fix(va[reference], 0.0)
    gen_buses = Set(d.bus for d in grid.devices if d.producer)
    for (i, b) in enumerate(grid.buses)
        v0 = abs(b.voltage)
        set_lower_bound(vm[i], i in gen_buses ? max(b.vmin, 0.95*v0) : b.vmin)
        set_upper_bound(vm[i], i in gen_buses ? min(b.vmax, 1.05*v0) : b.vmax)
        set_start_value(vm[i], v0)
        set_start_value(va[i], angle(b.voltage / grid.buses[reference].voltage))
    end
    return (; model, vm, va, p, q)
end

function market_dispatch(grid, points; caps, penalty=100.0, accounting=:max)
    penalty > 0 || throw(ArgumentError("Expected positive thermal penalty"))
    (; model, vm, va, p, q) = variables(grid, points)
    cost = market_cost(model, grid.devices, points, p)
    overload = ac_constraints(model, grid, vm, va, p, q; caps, accounting)
    @objective(model, Min, cost + penalty*overload)
    return solve!(model, vm, va, p, q)
end

function solve!(model, vm, va, p, q)
    optimize!(model)
    is_solved_and_feasible(model) || error("Dispatch failed: $(termination_status(model))")
    return (; voltage=value.(vm) .* cis.(value.(va)), power=complex.(value.(p), value.(q)),
            objective=objective_value(model), status=termination_status(model))
end

end
