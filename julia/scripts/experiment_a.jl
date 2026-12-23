include("../src/GOC3.jl")
include("../src/Dispatch.jl")
include("../src/Scenarios.jl")
include("../src/Baselines.jl")
using .GOC3, .Dispatch, .Scenarios, .Baselines, JSON, Statistics

function both_metrics(grid, result)
    return (; max=metrics(grid, result; accounting=:max),
              sum=metrics(grid, result; accounting=:sum))
end

function evaluate_case(case; accounting)
    fixed = optimize_controls(case; accounting)
    relaxed = optimize_controls(case; free=sort(collect(keys(case.shifts))), accounting)
    second = nothing
    pf_max = pf_sum = nothing
    if !isnothing(relaxed)
        taps = rounded(relaxed.shifts)
        second = optimize_controls(case; fixed=taps, start=relaxed.result, accounting)
        pf_max = Baselines.rounded_pf(case, relaxed, taps; accounting=:max)
        pf_sum = Baselines.rounded_pf(case, relaxed, taps; accounting=:sum)
    end
    eval_ctrl(x) = isnothing(x) ? nothing :
        both_metrics(control_grid(case.grid, x.shifts), x.result)
    return (;
        seed=case.seed,
        initial=both_metrics(case.grid, case.result),
        fixed=eval_ctrl(fixed),
        relaxed=eval_ctrl(relaxed),
        rounded=eval_ctrl(second),
        pf=(isnothing(pf_max) || isnothing(pf_sum)) ? nothing : (; max=pf_max, sum=pf_sum),
    )
end

function summarize_rows(rows, metric_key)
    shared = filter(r -> !isnothing(r.fixed) && !isnothing(r.rounded), rows)
    out = Dict{String,Any}("accepted" => length(rows), "shared" => length(shared))
    for stage in (:initial, :fixed, :relaxed, :rounded, :pf)
        vals = [getproperty(getproperty(r, stage), metric_key) for r in shared
                if !isnothing(getproperty(r, stage))]
        isempty(vals) && continue
        unique_lines = count(1:length(first(vals).excess)) do k
            any(v -> v.excess[k] > 1e-6, vals)
        end
        out[String(stage)] = Dict(
            "n" => length(vals),
            "ol_ttl" => mean(v.total for v in vals),
            "ll_max" => mean(v.peak for v in vals),
            "n_ol_lines" => mean(v.count for v in vals),
            "n_ol_terminals" => mean(v.terminals for v in vals),
            "vmax" => mean(v.vmax for v in vals),
            "vmean" => mean(v.vmean for v in vals),
            "zero_overload" => count(v -> v.total <= 1e-6, vals),
            "unique_lines" => unique_lines,
        )
    end
    return out
end

function run_mode(grid, pair, penalty, target, offset, accounting)
    rows = NamedTuple[]
    rejected = Dict{String,Int}()
    attempts = 0
    for i in 1:5target
        attempts = i
        seed = offset + i
        c = sample37(grid, seed, pair; penalty, accounting)
        if c isa Symbol
            k = String(c)
            rejected[k] = get(rejected, k, 0) + 1
            continue
        end
        push!(rows, evaluate_case(c; accounting))
        length(rows) == target && break
    end
    length(rows) == target || error("Exceeded attempt budget for accounting=$accounting")
    return (; accounting=String(accounting), attempts, rejected, rows)
end

function print_table(label, summary)
    println("\n=== $label (accepted=$(summary["accepted"]), shared=$(summary["shared"])) ===")
    println("stage     n    OL_ttl   LL_max   N_OL(line)  N_OL(term)  zero_OL  uniq")
    for stage in ("initial", "fixed", "relaxed", "rounded", "pf")
        haskey(summary, stage) || continue
        s = summary[stage]
        println(rpad(stage, 9), lpad(s["n"], 4), " ",
                lpad(round(s["ol_ttl"]; digits=4), 8), " ",
                lpad(round(s["ll_max"]; digits=2), 8), "% ",
                lpad(round(s["n_ol_lines"]; digits=3), 10), " ",
                lpad(round(s["n_ol_terminals"]; digits=3), 11), " ",
                lpad(s["zero_overload"], 8), " ",
                lpad(s["unique_lines"], 5))
    end
end

target = length(ARGS) >= 1 ? parse(Int, ARGS[1]) : 500
offset = length(ARGS) >= 2 ? parse(Int, ARGS[2]) : 20000
penalty = 100.0
pair = ["xfr_02", "xfr_12"]
grid = grid37()

res_max = run_mode(grid, pair, penalty, target, offset, :max)
res_sum = run_mode(grid, pair, penalty, target, offset, :sum)

max_seeds = Set(r.seed for r in res_max.rows if !isnothing(r.fixed) && !isnothing(r.rounded))
sum_seeds = Set(r.seed for r in res_sum.rows if !isnothing(r.fixed) && !isnothing(r.rounded))
common = intersect(max_seeds, sum_seeds)

matched_max = filter(r -> r.seed in common, res_max.rows)
matched_sum = filter(r -> r.seed in common, res_sum.rows)

report = Dict(
    "config" => Dict("target" => target, "offset" => offset, "penalty" => penalty, "pair" => pair),
    "obj_max" => Dict(
        "attempts" => res_max.attempts,
        "rejected" => res_max.rejected,
        "eval_max" => summarize_rows(res_max.rows, :max),
        "eval_sum" => summarize_rows(res_max.rows, :sum),
    ),
    "obj_sum" => Dict(
        "attempts" => res_sum.attempts,
        "rejected" => res_sum.rejected,
        "eval_max" => summarize_rows(res_sum.rows, :max),
        "eval_sum" => summarize_rows(res_sum.rows, :sum),
    ),
    "matched" => Dict(
        "count" => length(common),
        "obj_max_eval_max" => summarize_rows(matched_max, :max),
        "obj_max_eval_sum" => summarize_rows(matched_max, :sum),
        "obj_sum_eval_max" => summarize_rows(matched_sum, :max),
        "obj_sum_eval_sum" => summarize_rows(matched_sum, :sum),
    ),
)

mkpath("data")
open("data/experiment-a-accounting.json", "w") do io
    JSON.print(io, report, 2)
end

print_table("Obj=:max, Eval=:max (Frozen reference)", report["obj_max"]["eval_max"])
print_table("Obj=:max, Eval=:sum (Re-evaluated only)", report["obj_max"]["eval_sum"])
print_table("Obj=:sum, Eval=:sum (Directional objective)", report["obj_sum"]["eval_sum"])
print_table("Obj=:sum, Eval=:max (Directional obj, max eval)", report["obj_sum"]["eval_max"])
println("\nMatched converged seeds across both objectives: $(length(common))")
print_table("Matched: Obj=:max, Eval=:max", report["matched"]["obj_max_eval_max"])
print_table("Matched: Obj=:sum, Eval=:sum", report["matched"]["obj_sum_eval_sum"])
print_table("Matched: Obj=:sum, Eval=:max", report["matched"]["obj_sum_eval_max"])
