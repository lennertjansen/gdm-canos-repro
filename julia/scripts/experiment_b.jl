include("../src/GOC3.jl")
include("../src/Dispatch.jl")
include("../src/Scenarios.jl")
include("../src/Baselines.jl")
using .GOC3, .Dispatch, .Scenarios, .Baselines, JSON, Statistics, JuMP

function quantiles(xs)
    isempty(xs) && return Dict("mean" => 0.0, "min" => 0.0, "p10" => 0.0,
                               "median" => 0.0, "p90" => 0.0, "max" => 0.0)
    s = sort(collect(Float64, xs))
    q(p) = s[clamp(round(Int, 1 + p*(length(s)-1)), 1, length(s))]
    return Dict(
        "mean" => mean(s),
        "min" => first(s),
        "p10" => q(0.10),
        "median" => q(0.50),
        "p90" => q(0.90),
        "max" => last(s),
    )
end

function diagnose_second_stage_status(case, relaxed)
    taps = rounded(relaxed.shifts)
    grid = control_grid(case.grid, taps)
    slack = only(d.bus for d in grid.devices if d.uid == SLACK)
    (; model, vm, va, p, q) = Dispatch.variables(grid, case.points; reference=slack)
    for (i, d) in enumerate(grid.devices)
        s = case.result.power[i]
        d.uid == SLACK || fix(p[i], real(s); force=true)
        d.producer || fix(q[i], imag(s); force=true)
        set_start_value(p[i], real(relaxed.result.power[i]))
        set_start_value(q[i], imag(relaxed.result.power[i]))
    end
    for (i, v) in enumerate(relaxed.result.voltage)
        set_start_value(vm[i], abs(v))
        set_start_value(va[i], angle(v / relaxed.result.voltage[slack]))
    end
    overload = Dispatch.ac_constraints(model, grid, vm, va, p, q)
    @objective(model, Min, overload)
    optimize!(model)
    return String(Symbol(termination_status(model)))
end

function run_diagnostics(grid, pair, penalty, target, offset)
    n_lines = length(grid.lines)
    n_buses = length(grid.buses)
    gen_idx = [i for (i, d) in enumerate(grid.devices) if d.producer]
    load_idx = [i for (i, d) in enumerate(grid.devices) if !d.producer]
    gen_buses = Set(grid.devices[i].bus for i in gen_idx)
    slack_idx = only(i for i in gen_idx if grid.devices[i].uid == SLACK)

    # Accumulators for accepted scenarios
    accepted = 0
    rejected = Dict{String,Int}()
    attempts = 0

    # Demand accumulators
    avail_p = Float64[]
    min_p = Float64[]
    served_p = Float64[]
    served_ratio = Float64[]
    curtailed_p = Float64[]
    curtailed_scenarios = 0
    total_q_load = Float64[]
    agg_pf = Float64[]

    load_q_allows_neg = 0
    load_q_neg = 0
    load_q_pos = 0
    load_q_at_lo = 0
    load_q_at_hi = 0
    load_q_interior = 0
    load_p_at_lo = 0
    load_p_at_hi = 0
    load_p_interior = 0
    load_curt_count = zeros(Int, length(load_idx))
    load_curt_sum = zeros(Float64, length(load_idx))
    load_avail_sum = zeros(Float64, length(load_idx))
    load_prices = Float64[]
    gen_prices = Float64[]

    # Generator accumulators
    n_gen = length(gen_idx)
    gen_avail = zeros(Float64, n_gen)
    gen_disp = zeros(Float64, n_gen)
    gen_q_sum = zeros(Float64, n_gen)
    gen_off = zeros(Int, n_gen)
    gen_p_lo = zeros(Int, n_gen)
    gen_p_hi = zeros(Int, n_gen)
    gen_q_lo = zeros(Int, n_gen)
    gen_q_hi = zeros(Int, n_gen)
    total_gen_avail = Float64[]
    total_gen_disp = Float64[]
    losses_p = Float64[]
    slack_headroom = Float64[]

    # Line & transformer accumulators
    line_ol_count = zeros(Int, n_lines)
    line_ol_sum = zeros(Float64, n_lines)
    line_max_loading = zeros(Float64, n_lines)
    line_cap_hit = zeros(Int, n_lines)
    xfr_max_loading = 0.0
    xfr_at_limit_scenarios = 0

    # Voltage saturation accumulators
    gen_v_lo = 0
    gen_v_hi = 0
    gen_v_grid_lo = 0
    gen_v_grid_hi = 0
    gen_v_vals = Float64[]
    load_v_lo = 0
    load_v_hi = 0
    load_v_vals = Float64[]

    # Congestion concentration & baseline outcome accumulators
    nol_buckets = Dict{Int,Vector{NamedTuple}}()
    second_stage_failures = Dict{String,Any}[]
    shared_count = 0

    tol = 1e-5
    for i in 1:5target
        attempts = i
        seed = offset + i
        c = sample37(grid, seed, pair; penalty)
        if c isa Symbol
            k = String(c)
            rejected[k] = get(rejected, k, 0) + 1
            continue
        end
        accepted += 1
        pts = c.points
        pwr = c.result.power
        v = c.result.voltage

        # 1 & 2. Demand diagnostics
        ap = sum(pts[idx].pmax for idx in load_idx)
        mp = sum(pts[idx].pmin for idx in load_idx)
        sp = sum(real(pwr[idx]) for idx in load_idx)
        sq = sum(imag(pwr[idx]) for idx in load_idx)
        cp = ap - sp
        push!(avail_p, ap)
        push!(min_p, mp)
        push!(served_p, sp)
        push!(served_ratio, ap > 0 ? sp / ap : 1.0)
        push!(curtailed_p, cp)
        cp > tol && (curtailed_scenarios += 1)
        push!(total_q_load, sq)
        push!(agg_pf, hypot(sp, sq) > 0 ? sp / hypot(sp, sq) : 1.0)

        for (li, idx) in enumerate(load_idx)
            pt = pts[idx]
            p_val, q_val = real(pwr[idx]), imag(pwr[idx])
            load_avail_sum[li] += pt.pmax
            if pt.pmax - p_val > tol
                load_curt_count[li] += 1
                load_curt_sum[li] += pt.pmax - p_val
            end
            pt.qmin < -1e-6 && (load_q_allows_neg += 1)
            q_val < -1e-6 && (load_q_neg += 1)
            q_val > 1e-6 && (load_q_pos += 1)
            if abs(q_val - pt.qmin) <= tol
                load_q_at_lo += 1
            elseif abs(q_val - pt.qmax) <= tol
                load_q_at_hi += 1
            else
                load_q_interior += 1
            end
            if abs(p_val - pt.pmin) <= tol
                load_p_at_lo += 1
            elseif abs(p_val - pt.pmax) <= tol
                load_p_at_hi += 1
            else
                load_p_interior += 1
            end
            for blk in pt.blocks
                push!(load_prices, blk[1])
            end
        end

        # 3. Generator diagnostics
        ga = sum(pts[idx].pmax for idx in gen_idx)
        gd = sum(real(pwr[idx]) for idx in gen_idx)
        push!(total_gen_avail, ga)
        push!(total_gen_disp, gd)
        push!(losses_p, gd - sp)
        push!(slack_headroom, pts[slack_idx].pmax - real(pwr[slack_idx]))
        for (gi, idx) in enumerate(gen_idx)
            pt = pts[idx]
            p_val, q_val = real(pwr[idx]), imag(pwr[idx])
            gen_avail[gi] += pt.pmax
            gen_disp[gi] += p_val
            gen_q_sum[gi] += q_val
            pt.pmax <= 1e-9 && (gen_off[gi] += 1)
            abs(p_val - pt.pmin) <= tol && (gen_p_lo[gi] += 1)
            abs(p_val - pt.pmax) <= tol && (gen_p_hi[gi] += 1)
            abs(q_val - pt.qmin) <= tol && (gen_q_lo[gi] += 1)
            abs(q_val - pt.qmax) <= tol && (gen_q_hi[gi] += 1)
            for blk in pt.blocks
                push!(gen_prices, blk[1])
            end
        end

        # 4. Per-line and transformer loading
        for (k, b) in enumerate(c.grid.lines)
            sf, st = terminal_power(b, v[b.from], v[b.to])
            smax = max(abs(sf), abs(st))
            loading = smax / b.rating
            ex = max(0.0, smax - b.rating)
            if ex > 1e-6
                line_ol_count[k] += 1
                line_ol_sum[k] += ex
            end
            line_max_loading[k] = max(line_max_loading[k], 100 * loading)
            if loading >= c.caps[k] - 1e-4
                line_cap_hit[k] += 1
            end
        end
        xfr_peak = maximum(c.grid.transformers) do b
            sf, st = terminal_power(b, v[b.from], v[b.to])
            max(abs(sf), abs(st)) / b.rating
        end
        xfr_max_loading = max(xfr_max_loading, 100 * xfr_peak)
        xfr_peak >= 1.0 - 1e-4 && (xfr_at_limit_scenarios += 1)

        # 5. Voltage saturation
        for (bi, b) in enumerate(c.grid.buses)
            vm = abs(v[bi])
            if bi in gen_buses
                v0 = abs(b.voltage)
                lo = max(b.vmin, 0.95 * v0)
                hi = min(b.vmax, 1.05 * v0)
                push!(gen_v_vals, vm)
                abs(vm - lo) <= tol && (gen_v_lo += 1)
                abs(vm - hi) <= tol && (gen_v_hi += 1)
                abs(vm - b.vmin) <= tol && (gen_v_grid_lo += 1)
                abs(vm - b.vmax) <= tol && (gen_v_grid_hi += 1)
            else
                push!(load_v_vals, vm)
                abs(vm - b.vmin) <= tol && (load_v_lo += 1)
                abs(vm - b.vmax) <= tol && (load_v_hi += 1)
            end
        end

        # 6. Baseline comparison for NOL buckets & second-stage failures
        fixed = optimize_controls(c)
        relaxed = optimize_controls(c; free=sort(collect(keys(c.shifts))))
        second = isnothing(relaxed) ? nothing :
            optimize_controls(c; fixed=rounded(relaxed.shifts), start=relaxed.result)
        if !isnothing(fixed) && !isnothing(second)
            shared_count += 1
            bucket = min(c.initial.count, 5)
            push!(get!(nol_buckets, bucket, NamedTuple[]),
                  (; initial=c.initial.total, rounded=second.stats.total,
                     zero_after=second.stats.total <= 1e-6))
        elseif !isnothing(relaxed) && isnothing(second)
            status = diagnose_second_stage_status(c, relaxed)
            push!(second_stage_failures, Dict(
                "seed" => seed,
                "status" => status,
                "initial_ol" => c.initial.total,
                "initial_peak" => c.initial.peak,
                "initial_nol" => c.initial.count,
                "relaxed_ol" => relaxed.stats.total,
                "slack_headroom" => pts[slack_idx].pmax - real(pwr[slack_idx]),
                "served_ratio" => ap > 0 ? sp / ap : 1.0,
            ))
        end

        accepted == target && break
    end
    accepted == target || error("Exceeded attempt budget")

    # Assemble per-line table
    total_ol_mag = sum(line_ol_sum)
    total_ol_occ = sum(line_ol_count)
    line_rows = [
        Dict(
            "uid" => b.uid,
            "from" => grid.buses[b.from].uid,
            "to" => grid.buses[b.to].uid,
            "scaled_rating" => 0.079 * 0.8 * b.rating,
            "count" => line_ol_count[k],
            "freq_pct" => 100 * line_ol_count[k] / accepted,
            "ol_share_pct" => total_ol_mag > 0 ? 100 * line_ol_sum[k] / total_ol_mag : 0.0,
            "occ_share_pct" => total_ol_occ > 0 ? 100 * line_ol_count[k] / total_ol_occ : 0.0,
            "mean_excess_when_ol" => line_ol_count[k] > 0 ? line_ol_sum[k] / line_ol_count[k] : 0.0,
            "max_loading_pct" => line_max_loading[k],
            "cap_hits" => line_cap_hit[k],
        )
        for (k, b) in enumerate(grid.lines) if line_ol_count[k] > 0
    ]
    sort!(line_rows; by=r -> r["ol_share_pct"], rev=true)

    hhi_mag = sum((r["ol_share_pct"] / 100)^2 for r in line_rows)
    hhi_occ = sum((r["occ_share_pct"] / 100)^2 for r in line_rows)

    gen_rows = [
        let d = grid.devices[idx]
            renewable = all(c -> all(b -> iszero(first(b)), c), d.profile["cost"]) &&
                        !allequal(d.profile["p_ub"])
            Dict(
                "uid" => d.uid,
                "bus" => grid.buses[d.bus].uid,
                "renewable" => renewable,
                "is_slack" => d.uid == SLACK,
                "mean_avail_p" => gen_avail[gi] / accepted,
                "mean_disp_p" => gen_disp[gi] / accepted,
                "util_pct" => gen_avail[gi] > 0 ? 100 * gen_disp[gi] / gen_avail[gi] : 0.0,
                "mean_q" => gen_q_sum[gi] / accepted,
                "off_pct" => 100 * gen_off[gi] / accepted,
                "p_at_lo_pct" => 100 * gen_p_lo[gi] / accepted,
                "p_at_hi_pct" => 100 * gen_p_hi[gi] / accepted,
                "q_at_lo_pct" => 100 * gen_q_lo[gi] / accepted,
                "q_at_hi_pct" => 100 * gen_q_hi[gi] / accepted,
            )
        end
        for (gi, idx) in enumerate(gen_idx)
    ]

    nol_summary = Dict(
        (k == 5 ? "5+" : string(k)) => Dict(
            "n" => length(v),
            "mean_initial_ol" => mean(x.initial for x in v),
            "mean_rounded_ol" => mean(x.rounded for x in v),
            "zero_after_rounded" => count(x -> x.zero_after, v),
        )
        for (k, v) in sort(collect(nol_buckets); by=first)
    )

    n_load_inst = accepted * length(load_idx)
    n_gen_bus_inst = accepted * length(gen_buses)
    n_load_bus_inst = accepted * (n_buses - length(gen_buses))

    return Dict(
        "config" => Dict("target" => target, "offset" => offset, "penalty" => penalty, "pair" => pair),
        "sampling" => Dict("attempts" => attempts, "accepted" => accepted,
                           "shared" => shared_count, "rejected" => rejected),
        "demand" => Dict(
            "available_p" => quantiles(avail_p),
            "min_p" => quantiles(min_p),
            "served_p" => quantiles(served_p),
            "served_ratio" => quantiles(served_ratio),
            "curtailed_p" => quantiles(curtailed_p),
            "curtailed_scenarios" => curtailed_scenarios,
            "curtailed_scenarios_pct" => 100 * curtailed_scenarios / accepted,
            "total_q_load" => quantiles(total_q_load),
            "aggregate_power_factor" => quantiles(agg_pf),
            "load_instances" => n_load_inst,
            "q_allows_injection_pct" => 100 * load_q_allows_neg / n_load_inst,
            "q_injecting_pct" => 100 * load_q_neg / n_load_inst,
            "q_consuming_pct" => 100 * load_q_pos / n_load_inst,
            "q_at_lo_pct" => 100 * load_q_at_lo / n_load_inst,
            "q_at_hi_pct" => 100 * load_q_at_hi / n_load_inst,
            "q_interior_pct" => 100 * load_q_interior / n_load_inst,
            "p_at_lo_pct" => 100 * load_p_at_lo / n_load_inst,
            "p_at_hi_pct" => 100 * load_p_at_hi / n_load_inst,
            "p_interior_pct" => 100 * load_p_interior / n_load_inst,
            "load_block_prices" => quantiles(load_prices),
            "gen_block_prices" => quantiles(gen_prices),
            "top_curtailed_loads" => sort([
                Dict(
                    "uid" => grid.devices[load_idx[li]].uid,
                    "curt_freq_pct" => 100 * load_curt_count[li] / accepted,
                    "mean_curt_p" => load_curt_sum[li] / accepted,
                    "curt_share_of_avail_pct" => load_avail_sum[li] > 0 ?
                        100 * load_curt_sum[li] / load_avail_sum[li] : 0.0,
                )
                for li in eachindex(load_idx) if load_curt_count[li] > 0
            ]; by=r -> r["mean_curt_p"], rev=true)[1:min(10, count(>(0), load_curt_count))],
        ),
        "generation" => Dict(
            "total_available_p" => quantiles(total_gen_avail),
            "total_dispatched_p" => quantiles(total_gen_disp),
            "losses_p" => quantiles(losses_p),
            "slack_headroom_p" => quantiles(slack_headroom),
            "per_generator" => gen_rows,
        ),
        "congestion" => Dict(
            "unique_overloaded_lines" => length(line_rows),
            "top1_mag_share_pct" => isempty(line_rows) ? 0.0 : line_rows[1]["ol_share_pct"],
            "top3_mag_share_pct" => sum(r["ol_share_pct"] for r in line_rows[1:min(3, length(line_rows))]),
            "top1_occ_share_pct" => isempty(line_rows) ? 0.0 : line_rows[1]["occ_share_pct"],
            "hhi_mag" => hhi_mag,
            "hhi_occ" => hhi_occ,
            "total_cap_hits" => sum(line_cap_hit),
            "xfr_max_loading_pct" => xfr_max_loading,
            "xfr_at_limit_scenarios" => xfr_at_limit_scenarios,
            "nol_buckets" => nol_summary,
            "per_line" => line_rows,
        ),
        "voltage" => Dict(
            "gen_buses" => Dict(
                "vm" => quantiles(gen_v_vals),
                "at_band_lo_pct" => 100 * gen_v_lo / n_gen_bus_inst,
                "at_band_hi_pct" => 100 * gen_v_hi / n_gen_bus_inst,
                "at_grid_vmin_pct" => 100 * gen_v_grid_lo / n_gen_bus_inst,
                "at_grid_vmax_pct" => 100 * gen_v_grid_hi / n_gen_bus_inst,
            ),
            "non_gen_buses" => Dict(
                "vm" => quantiles(load_v_vals),
                "at_vmin_pct" => 100 * load_v_lo / n_load_bus_inst,
                "at_vmax_pct" => 100 * load_v_hi / n_load_bus_inst,
            ),
        ),
        "second_stage_failures" => Dict(
            "count" => length(second_stage_failures),
            "status_counts" => Dict(
                s => count(f -> f["status"] == s, second_stage_failures)
                for s in unique(f["status"] for f in second_stage_failures)
            ),
            "cases" => second_stage_failures,
        ),
    )
end

function print_summary(rep)
    s = rep["sampling"]
    d = rep["demand"]
    g = rep["generation"]
    c = rep["congestion"]
    v = rep["voltage"]
    f = rep["second_stage_failures"]

    println("=== Experiment B: Operating State Diagnostics (37-bus D1) ===")
    println("Sampling: attempts=$(s["attempts"]), accepted=$(s["accepted"]), shared=$(s["shared"]), rejected=$(s["rejected"])")

    println("\n--- 1. Available vs Served Demand ---")
    println("Available P: mean=$(round(d["available_p"]["mean"]; digits=3)) pu (p10=$(round(d["available_p"]["p10"]; digits=3)), p90=$(round(d["available_p"]["p90"]; digits=3)))")
    println("Served P:    mean=$(round(d["served_p"]["mean"]; digits=3)) pu (ratio mean=$(round(100*d["served_ratio"]["mean"]; digits=2))%, min=$(round(100*d["served_ratio"]["min"]; digits=2))%)")
    println("Curtailed:   $(d["curtailed_scenarios"])/$(s["accepted"]) scenarios ($(round(d["curtailed_scenarios_pct"]; digits=1))%), mean curtailed=$(round(d["curtailed_p"]["mean"]; digits=4)) pu")
    println("Load P bounds: at_pmin=$(round(d["p_at_lo_pct"]; digits=1))%, at_pmax=$(round(d["p_at_hi_pct"]; digits=1))%, interior=$(round(d["p_interior_pct"]; digits=1))%")
    println("Prices (median/p90/max): load=$(round(d["load_block_prices"]["median"]; digits=1))/$(round(d["load_block_prices"]["p90"]; digits=1))/$(round(d["load_block_prices"]["max"]; digits=1)), gen=$(round(d["gen_block_prices"]["median"]; digits=1))/$(round(d["gen_block_prices"]["p90"]; digits=1))/$(round(d["gen_block_prices"]["max"]; digits=1))")

    println("\n--- 2. Reactive Demand ---")
    println("Total Q_load: mean=$(round(d["total_q_load"]["mean"]; digits=3)) pu (min=$(round(d["total_q_load"]["min"]; digits=3)), median=$(round(d["total_q_load"]["median"]; digits=3)), max=$(round(d["total_q_load"]["max"]; digits=3)))")
    println("Load Q behavior: allows_neg=$(round(d["q_allows_injection_pct"]; digits=1))%, injecting(Q<0)=$(round(d["q_injecting_pct"]; digits=1))%, consuming(Q>0)=$(round(d["q_consuming_pct"]; digits=1))%")
    println("Load Q bounds:   at_qmin=$(round(d["q_at_lo_pct"]; digits=1))%, at_qmax=$(round(d["q_at_hi_pct"]; digits=1))%, interior=$(round(d["q_interior_pct"]; digits=1))%")

    println("\n--- 3. Generator Dispatch & Commitment ---")
    println("Total Gen P: avail=$(round(g["total_available_p"]["mean"]; digits=3)), disp=$(round(g["total_dispatched_p"]["mean"]; digits=3)), losses=$(round(g["losses_p"]["mean"]; digits=4)) pu")
    println("Slack headroom: mean=$(round(g["slack_headroom_p"]["mean"]; digits=3)) pu (min=$(round(g["slack_headroom_p"]["min"]; digits=3)))")
    println("uid     bus     ren  availP  dispP  util%   meanQ  off%  pLo%  pHi%  qLo%  qHi%")
    for r in g["per_generator"]
        println(rpad(r["uid"], 8), rpad(r["bus"], 8), rpad(r["renewable"] ? "Y" : "N", 4),
                lpad(round(r["mean_avail_p"]; digits=2), 7),
                lpad(round(r["mean_disp_p"]; digits=2), 7),
                lpad(round(r["util_pct"]; digits=1), 7),
                lpad(round(r["mean_q"]; digits=2), 7),
                lpad(round(r["off_pct"]; digits=1), 6),
                lpad(round(r["p_at_lo_pct"]; digits=1), 6),
                lpad(round(r["p_at_hi_pct"]; digits=1), 6),
                lpad(round(r["q_at_lo_pct"]; digits=1), 6),
                lpad(round(r["q_at_hi_pct"]; digits=1), 6))
    end

    println("\n--- 4. Top Overloaded Lines (of $(c["unique_overloaded_lines"]) unique) ---")
    println("Concentration: top1_mag=$(round(c["top1_mag_share_pct"]; digits=1))%, top3_mag=$(round(c["top3_mag_share_pct"]; digits=1))%, top1_occ=$(round(c["top1_occ_share_pct"]; digits=1))%, HHI_mag=$(round(c["hhi_mag"]; digits=3)), cap_hits=$(c["total_cap_hits"])")
    println("Transformers: max_loading=$(round(c["xfr_max_loading_pct"]; digits=1))%, scenarios_at_limit=$(c["xfr_at_limit_scenarios"])")
    println("uid     from    to      cnt  freq%  magSh%  occSh%  meanEx  maxLd%  capHit")
    for r in c["per_line"][1:min(10, length(c["per_line"]))]
        println(rpad(r["uid"], 8), rpad(r["from"], 8), rpad(r["to"], 8),
                lpad(r["count"], 4),
                lpad(round(r["freq_pct"]; digits=1), 7),
                lpad(round(r["ol_share_pct"]; digits=1), 8),
                lpad(round(r["occ_share_pct"]; digits=1), 8),
                lpad(round(r["mean_excess_when_ol"]; digits=3), 8),
                lpad(round(r["max_loading_pct"]; digits=1), 8),
                lpad(r["cap_hits"], 7))
    end

    println("\n--- 5. NOL Buckets (shared=$(s["shared"])) ---")
    for k in sort(collect(keys(c["nol_buckets"])))
        b = c["nol_buckets"][k]
        println("NOL=$k: n=$(b["n"]), init_OL=$(round(b["mean_initial_ol"]; digits=3)), rounded_OL=$(round(b["mean_rounded_ol"]; digits=3)), zero_after=$(b["zero_after_rounded"])")
    end

    println("\n--- 6. Voltage Saturation & Second-Stage Failures ---")
    gb = v["gen_buses"]
    nb = v["non_gen_buses"]
    println("Gen buses:     vm mean=$(round(gb["vm"]["mean"]; digits=4)) (min=$(round(gb["vm"]["min"]; digits=4)), max=$(round(gb["vm"]["max"]; digits=4))), at_band_lo=$(round(gb["at_band_lo_pct"]; digits=1))%, at_band_hi=$(round(gb["at_band_hi_pct"]; digits=1))%")
    println("Non-gen buses: vm mean=$(round(nb["vm"]["mean"]; digits=4)) (min=$(round(nb["vm"]["min"]; digits=4)), max=$(round(nb["vm"]["max"]; digits=4))), at_vmin=$(round(nb["at_vmin_pct"]; digits=1))%, at_vmax=$(round(nb["at_vmax_pct"]; digits=1))%")
    println("Second-stage failures: count=$(f["count"]), statuses=$(f["status_counts"])")
end

target = length(ARGS) >= 1 ? parse(Int, ARGS[1]) : 500
offset = length(ARGS) >= 2 ? parse(Int, ARGS[2]) : 20000
penalty = 100.0
pair = ["xfr_02", "xfr_12"]
grid = grid37()

rep = run_diagnostics(grid, pair, penalty, target, offset)
mkpath("data")
open("data/experiment-b-diagnostics.json", "w") do io
    JSON.print(io, rep, 2)
end
print_summary(rep)
