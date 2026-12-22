include("../src/GOC3.jl")
include("../src/Dispatch.jl")
include("../src/Scenarios.jl")
include("../src/Baselines.jl")
using .Scenarios, .Baselines, JSON, Random

function main()
    grid = grid37()
    cases = filter(x -> !(x isa Symbol), [sample37(grid,i,String[]) for i in 1:24])
    println("Accepted ",length(cases)," initial ",sum(c.initial.total for c in cases)/length(cases))
    scores = placement_search(cases; report=x -> (println(x); flush(stdout)))
    random = rand(Xoshiro(123),scores,100)
    println("Best ",first(scores)," random 100 ",argmin(s -> s.score,random))
    println("Failed pairs ",count(s -> s.failures>0,scores))
    mkpath("data")
    JSON.json("data/placement.json",scores)
end
main()
