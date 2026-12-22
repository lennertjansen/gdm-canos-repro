include("../src/GOC3.jl")
include("../src/Dispatch.jl")
include("../src/Scenarios.jl")
include("../src/Baselines.jl")
using .Scenarios, .Baselines, JSON, Statistics

function report(rows, attempts, penalty, rejected)
    shared = filter(r -> !isnothing(r.fixed) && !isnothing(r.rounded), rows)
    println("penalty=$penalty attempts=$attempts accepted=$(length(rows)) shared=$(length(shared)) rejected=$rejected")
    for k in (:initial,:fixed,:rounded,:pf)
        stats = filter(!isnothing,getproperty.(shared,k))
        isempty(stats) && continue
        println(k," n=",length(stats)," ", [round(mean(getproperty.(stats,m));digits=5)
            for m in (:total,:peak,:count,:vmax,:vmean)])
    end
    flush(stdout)
end

function pilot(grid, pair, penalty, target, offset)
    rows = NamedTuple[]
    rejected = Dict{Symbol,Int}()
    open("data/pilot-$(offset)-$(penalty).jsonl","w") do io
        for i in 1:5target
            seed = offset+i
            c = sample37(grid,seed,pair;penalty)
            if c isa Symbol
                rejected[c] = get(rejected,c,0)+1
                println(io,JSON.json((;seed,rejected=c)))
                continue
            end
            m = compare(c)
            push!(rows,m)
            println(io,JSON.json((;seed,penalty,shifts=c.shifts,period=c.period,m...)))
            if length(rows) in (10,50,target) || length(rows)%100 == 0
                flush(io)
                report(rows,i,penalty,rejected)
            end
            length(rows) == target && return
        end
        error("Exceeded attempt budget")
    end
end

grid = grid37()
pair = ["xfr_02","xfr_12"]
println("OLttl, LLmax, NOL, Vmax, Vmean")
pilot(grid,pair,100,500,20000)
for penalty in (100,10,1000)
    pilot(grid,pair,penalty,100,30000)
end
