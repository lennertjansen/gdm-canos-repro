# Replay a fixed set of attempts, including rejected and failed cases.
using JSON, SHA, Statistics, TOML
include("../src/GOC3.jl")
include("../src/Dispatch.jl")
include("../src/Scenarios.jl")
include("../src/Baselines.jl")
using .Scenarios, .Baselines

function configuration(path)
    c = TOML.parsefile(path)
    Set(keys(c)) == Set(["first_seed", "attempts", "penalty", "accounting"]) ||
        error("Expected first_seed, attempts, penalty and accounting")
    c["first_seed"] isa Int && c["first_seed"] >= 0 || error("Invalid first_seed")
    c["attempts"] isa Int && c["attempts"] > 0 || error("Invalid attempts")
    c["penalty"] isa Union{Int,Float64} && isfinite(c["penalty"]) && c["penalty"] > 0 ||
        error("Expected a positive finite penalty")
    c["accounting"] in ("max", "sum") || error("Expected max or sum accounting")
    return c
end

digest(bytes) = bytes2hex(sha256(bytes))

function provenance(config; inputs=["data/goc3/E1/D1/C3E1N00037D1/scenario_114.json"])
    root = normpath(@__DIR__, "../..")
    inputs = ["julia/Project.toml", "julia/Manifest.toml", "julia/scripts/replay.jl", inputs...]
    append!(inputs, ["julia/src/$f" for f in readdir(joinpath(root, "julia/src")) if endswith(f, ".jl")])
    hashes = Dict(f => digest(read(joinpath(root, f))) for f in inputs)
    return JSON.json((; config, julia=string(VERSION), sha256=hashes); sort_keys=true)
end

function publish(path, content)
    # Interruptions leave at most a temporary file outside the checkpoint set.
    mktemp(dirname(path)) do tmp, io
        write(io, content)
        close(io)
        mv(tmp, path)
    end
end

function attempt(grid, seed, config)
    accounting = Symbol(config["accounting"])
    c = sample37(grid, seed, ["xfr_02", "xfr_12"]; penalty=config["penalty"], accounting)
    c isa Symbol && return (; seed, rejected=c)
    return (; seed, period=c.period, shifts=c.shifts, compare(c; accounting)...)
end

function checkpoint(draw, dir, seed, fingerprint)
    path = joinpath(dir, "$seed.json")
    if !isfile(path)
        row = JSON.parse(JSON.json(draw(seed)))
        checksum = digest(fingerprint * JSON.json(row; sort_keys=true))
        publish(path, JSON.json((; row, checksum)))
    end
    record = JSON.parsefile(path)
    row = record["row"]
    row["seed"] == seed && digest(fingerprint * JSON.json(row; sort_keys=true)) == record["checksum"] ||
        error("Invalid checkpoint for seed $seed")
    return row
end

function summarize(rows)
    accepted = filter(r -> !haskey(r, "rejected"), rows)
    shared = filter(r -> !isnothing(r["fixed"]) && !isnothing(r["rounded"]), accepted)
    failures = [r["seed"] for r in accepted if !isnothing(r["relaxed"]) && isnothing(r["rounded"])]
    rejected = Dict{String,Int}()
    for row in rows
        haskey(row, "rejected") || continue
        reason = row["rejected"]
        rejected[reason] = get(rejected, reason, 0) + 1
    end
    stages = Dict()
    for stage in ("initial", "fixed", "relaxed", "rounded", "pf")
        vals = [r[stage] for r in shared if !isnothing(r[stage])]
        isempty(vals) && continue
        stages[stage] = (; n=length(vals), ol_ttl=mean(v["total"] for v in vals),
                         ll_max=mean(v["peak"] for v in vals), n_ol_lines=mean(v["count"] for v in vals))
    end
    return (; attempts=length(rows), accepted=length(accepted), rejected, shared=length(shared),
            second_stage_failures=failures, stages)
end

function replay(config_path, dir)
    config = configuration(config_path)
    first = config["first_seed"]
    seeds = first:Base.checked_add(first, config["attempts"] - 1)
    grid = grid37()
    run_replay(seed -> attempt(grid, seed, config), dir, seeds, provenance(config))
end

function run_replay(draw, dir, seeds, manifest)
    path = joinpath(dir, "manifest.json")
    if !isdir(dir)
        mkdir(dir)
        publish(path, manifest)
    end
    read(path, String) == manifest || error("Manifest mismatch. Use a new run directory.")
    fingerprint = digest(manifest)
    rows = [checkpoint(draw, dir, seed, fingerprint) for seed in seeds]
    summary = JSON.json(summarize(rows); sort_keys=true)
    output = joinpath(dir, "summary.json")
    if isfile(output)
        read(output, String) == summary || error("Summary mismatch")
    else
        publish(output, summary)
    end
    println(summary)
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 2 || error("Usage: replay.jl CONFIG.toml NEW_OR_RESUMED_DIRECTORY")
    replay(ARGS...)
end
