using Test
include("../src/GOC3.jl")

using .GOC3

@testset "Branch power" begin
    y = inv(0.01 + 0.1im)
    yf, yt = 0.02im, 0.01im
    tap = 1.05cis(0.15)
    b = Branch("test", 1, 2, y, yf, yt, tap, 2.0, true)
    vf, vt = 1.02cis(0.2), 0.98cis(-0.05)
    sf, st = terminal_power(b, vf, vt)
    @test real(sf + st) ≈ abs2(vf/tap - vt) * real(y)
    open_branch = Branch("open", 1, 2, y, yf, yt, tap, 2.0, false)
    @test terminal_power(open_branch, vf, vt) == (0, 0)
end

const ROOT = joinpath(@__DIR__, "../../data/goc3/E1")

@testset "Event 1 division $d" for d in 1:3
    small = read_scenario(joinpath(ROOT, "D$d", "C3E1N00037D$d", "scenario_114.json"))
    large = read_scenario(joinpath(ROOT, "D$d", "C3E1N00600D$d", "scenario_130.json"))
    @test equipment_counts(small) ==
          (buses=37, lines=43, transformers=14, generators=8, loads=26)
    @test equipment_counts(large) ==
          (buses=617, lines=723, transformers=130, generators=94, loads=405)
    @test length(Set(dev.bus for dev in large.devices if dev.producer)) == 67
    @test small.periods == large.periods == (18, 48, 42)[d]
    @test initial_state(small).lines ≈ 0.027883 atol=1e-6
    @test all(dev.uid == dev.profile["uid"] for dev in large.devices)
end
