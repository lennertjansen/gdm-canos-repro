module Baselines

using JuMP
using ..Scenarios, ..GOC3, ..Dispatch

export optimize_controls, compare, rounded, placement_search

function optimize_controls(case; free=String[], fixed=case.shifts, start=case.result, accounting=:max,
                           slacks=(SLACK,))
    grid = control_grid(case.grid, fixed)
    # Co-located balancing generators share one angle reference.
    buses = [d.bus for d in grid.devices if d.producer && d.uid in slacks]
    length(buses) == length(slacks) || error("Unknown or duplicate slack generator")
    slack = only(unique(buses))
    (; model, vm, va, p, q) = Dispatch.variables(grid, case.points; reference=slack)
    for (i,d) in enumerate(grid.devices)
        s = case.result.power[i]
        d.uid in slacks || fix(p[i], real(s); force=true)
        d.producer || fix(q[i], imag(s); force=true)
        set_start_value(p[i], real(start.power[i]))
        set_start_value(q[i], imag(start.power[i]))
    end
    for (i,v) in enumerate(start.voltage)
        set_start_value(vm[i], abs(v))
        set_start_value(va[i], angle(v/start.voltage[slack]))
    end
    phi = Dict(id => @variable(model, lower_bound=-0.3, upper_bound=0.3,
                               start=get(fixed,id,0.0)) for id in free)
    overload = Dispatch.ac_constraints(model, grid, vm, va, p, q; shifts=phi, accounting)
    @objective(model, Min, overload)
    result = try
        Dispatch.solve!(model,vm,va,p,q)
    catch e
        e isa ErrorException && startswith(e.msg,"Dispatch failed:") || rethrow()
        return nothing
    end
    shifts = merge(fixed, Dict(id => value(x) for (id,x) in phi))
    solved = control_grid(grid,shifts)
    maximum(abs,diagnose(solved,result.voltage,result.power).mismatch) <= 1e-6 || return nothing
    return (; result, shifts, stats=metrics(solved,result; accounting))
end

rounded(shifts) = Dict(id => TAP*round(Int, phi/TAP) for (id,phi) in shifts)

function placement_search(cases; report=println)
    ids = [b.uid for b in first(cases).grid.transformers]
    scores = NamedTuple[]
    best = Inf
    for i in eachindex(ids), j in i+1:length(ids)
        pair = [ids[i],ids[j]]
        solves = [optimize_controls(c; free=pair) for c in cases]
        failures = count(isnothing,solves)
        score = failures == 0 ? sum(s.stats.total for s in solves)/length(cases) : Inf
        push!(scores,(; pair,score,failures))
        if score < best
            best = score
            report((; step=length(scores),pair,score))
        end
    end
    isfinite(best) || error("No placement solved every case")
    return sort!(scores; by=x -> x.score)
end

# Single-stage variant for the 37-bus case (one generator per generator bus).
# Solve only AC equalities at rounded taps. Saturated PV buses stay PQ.
function rounded_pf(case, relaxed, fixed; accounting=:max)
    grid = control_grid(case.grid, fixed)
    slack = only(d.bus for d in grid.devices if d.uid == SLACK)
    (; model, vm, va, p, q) = Dispatch.variables(grid,case.points; reference=slack)
    for (i,v) in enumerate(relaxed.result.voltage)
        delete_upper_bound(vm[i])
        set_lower_bound(vm[i],0.0)
        set_start_value(vm[i],abs(v))
        set_start_value(va[i],angle(v))
    end
    for (i,d) in enumerate(grid.devices)
        if d.uid == SLACK
            delete_lower_bound(p[i])
            delete_upper_bound(p[i])
        else
            fix(p[i],real(case.result.power[i]); force=true)
        end
        if d.producer && case.points[i].qmin < case.points[i].qmax
            delete_lower_bound(q[i])
            delete_upper_bound(q[i])
            fix(vm[d.bus],abs(relaxed.result.voltage[d.bus]); force=true)
        else
            fix(q[i],imag(case.result.power[i]); force=true)
        end
    end
    Dispatch.ac_constraints(model,grid,vm,va,p,q; thermal=false)
    while true
        optimize!(model)
        is_solved_and_feasible(model) || return nothing
        power = complex.(value.(p),value.(q))
        voltage = value.(vm) .* cis.(value.(va))
        switched = false
        for (i,d) in enumerate(grid.devices)
            is_fixed(q[i]) && continue
            a = case.points[i]
            limit = clamp(imag(power[i]),a.qmin,a.qmax)
            if abs(limit-imag(power[i])) > 1e-7
                fix(q[i],limit)
                unfix(vm[d.bus])
                set_lower_bound(vm[d.bus],0.0)
                switched = true
            end
        end
        switched && continue
        maximum(abs,diagnose(grid,voltage,power).mismatch) <= 1e-6 || return nothing
        return metrics(grid,(;voltage,power); accounting)
    end
end

function compare(case; single=true, accounting=:max, slacks=(SLACK,))
    single && slacks != (SLACK,) && error("Single-stage PF requires the 37-bus slack")
    fixed = optimize_controls(case; accounting, slacks)
    relaxed = optimize_controls(case; free=sort(collect(keys(case.shifts))), accounting, slacks)
    second = pf = nothing
    if !isnothing(relaxed)
        taps = rounded(relaxed.shifts)
        second = optimize_controls(case; fixed=taps, start=relaxed.result, accounting, slacks)
        single && (pf = rounded_pf(case,relaxed,taps; accounting))
    end
    stats(x) = isnothing(x) ? nothing : x.stats
    return (; initial=case.initial, fixed=stats(fixed), relaxed=stats(relaxed),
            rounded=stats(second), pf)
end

end
