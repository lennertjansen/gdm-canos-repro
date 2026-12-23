using Test
include("../scripts/replay.jl")

@testset "Checkpoint recovery" begin
    config = "julia/config/pilot.toml"
    dir = joinpath(mktempdir(), "replay")
    cp("data/replay", dir)
    summary = joinpath(dir, "summary.json")
    expected = read(summary)
    first = joinpath(dir, "20001.json")
    last = joinpath(dir, "20616.json")
    stamp = mtime(first)
    rm(summary)
    rm(last)
    replay(config, dir)
    @test mtime(first) == stamp
    @test read(summary) == expected

    mktempdir() do tmp
        changed = joinpath(tmp, "other.toml")
        write(changed, replace(read(config, String), "max" => "sum"))
        @test_throws "Manifest mismatch" replay(changed, dir)
        write(changed, replace(read(changed, String), "616" => "1"))
        out = joinpath(tmp, "sum")
        replay(changed, out)
        row = JSON.parsefile(joinpath(out, "20001.json"))["row"]
        case = sample37(grid37(), 20001, ["xfr_02", "xfr_12"]; penalty=100, accounting=:sum)
        reference = compare(case; accounting=:sum)
        @test row["initial"]["total"] ≈ reference.initial.total
        @test row["rounded"]["total"] ≈ reference.rounded.total

        write(changed, replace(read(config, String), "616" => "0"))
        @test_throws "Invalid attempts" replay(changed, dir)
    end
    original = read(first)
    try
        cp(last, first; force=true)
        @test_throws "Invalid checkpoint" replay(config, dir)
        write(first, replace(String(copy(original)), "period" => "invalid"))
        @test_throws "Invalid checkpoint" replay(config, dir)
    finally
        write(first, original)
    end
end
