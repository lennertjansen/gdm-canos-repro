using Test
include("../src/GOC3.jl")
include("../src/Dispatch.jl")
using .GOC3, .Dispatch

@testset "Branch power" begin
    y = inv(0.01 + 0.1im)
    yf, yt = 0.02im, 0.01im
    tap = 1.05cis(0.15)
    b = Branch("test", 1, 2, y, yf, yt, tap, 2.0, true)
    vf, vt = 1.02cis(0.2), 0.98cis(-0.05)
    sf, st = terminal_power(b, vf, vt)
    pf, qf = Dispatch.flow(y, yf, abs(vf/tap), abs(vt), angle(vf/tap/vt))
    pt, qt = Dispatch.flow(y, yt, abs(vt), abs(vf/tap), angle(vt*tap/vf))
    @test sf ≈ complex(pf, qf)
    @test st ≈ complex(pt, qt)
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
    @test_throws ArgumentError reference_dispatch(small, 0)

    result = reference_dispatch(small, 1)
    state = diagnose(small, result.voltage, result.power)
    @test maximum(abs, state.mismatch) < 1e-7
    @test 0 < max(state.lines, state.transformers) < 1
    @test result.objective < 0
    @test all(b.vmin <= abs(v) <= b.vmax for (b,v) in zip(small.buses, result.voltage))
    @test all(zip(small.devices, result.power)) do (dev, s)
        bounds = Dispatch.operating_point(dev, 1)
        bounds.pmin - 1e-7 <= real(s) <= bounds.pmax + 1e-7 &&
        bounds.qmin - 1e-7 <= imag(s) <= bounds.qmax + 1e-7
    end
end

@testset "Congested dispatch" begin
    g = read_scenario(joinpath(ROOT, "D1/C3E1N00037D1/scenario_114.json"))
    grid = control_grid(g, Dict("xfr_00" => 0.01875); scale=0.079*0.8)
    @test angle(first(grid.transformers).tap) ≈ 0.01875
    @test_throws ArgumentError control_grid(g, Dict("unknown" => 0))
    pts = [Dispatch.operating_point(d, 1) for d in g.devices]
    result = market_dispatch(grid, pts; caps=fill(1.45,43))
    m = metrics(grid, result)
    m_sum = metrics(grid, result; accounting=:sum)
    @show m.total m.peak m.count
    @test m.total > 0 && m.count > 0
    @test 100 < m.peak <= 145.0001
    @test m.vmax < 1e-7
    @test m.total <= m_sum.total <= 2 * m.total + 1e-9
    @test m.peak ≈ m_sum.peak
    @test m.count == m_sum.count
    @test m.count <= m_sum.terminals <= 2 * m.count
    @test maximum(abs, diagnose(grid,result.voltage,result.power).mismatch) < 1e-7
    result_sum = market_dispatch(grid, pts; caps=fill(1.45,43), accounting=:sum)
    @test maximum(abs, diagnose(grid,result_sum.voltage,result_sum.power).mismatch) < 1e-7
    @test_throws ArgumentError metrics(grid, result; accounting=:invalid)
    @test_throws ArgumentError market_dispatch(grid, pts; caps=fill(1.45,43), accounting=:invalid)
end

include("../src/Scenarios.jl")
using .Scenarios, Random
@testset "Perturbation" begin
    g = grid37()
    a = perturb(Xoshiro(1),g)
    @test a == perturb(Xoshiro(1),g)
    @test a != perturb(Xoshiro(2),g)
    @test all(1.4 .<= a.caps .<= 1.5)
    @test all(x.pmin <= x.pmax for x in a.points)
    @test all(issorted(first.(x.blocks); rev=true) for (x,d) in zip(a.points,g.devices) if !d.producer)
end

include("../src/Baselines.jl")
using .Baselines
@testset "Post-market controls" begin
    grid = grid37()
    pair = ["xfr_02","xfr_12"]
    c = first(x for x in (sample37(grid,i,pair) for i in 1:24) if !(x isa Symbol))
    m = compare(c)
    @show m.initial.total m.fixed.total m.relaxed.total m.rounded.total m.pf.total
    @test m.fixed.total <= m.initial.total + 1e-6
    @test m.relaxed.total <= m.fixed.total + 1e-6
    @test m.relaxed.total <= m.rounded.total + 1e-6
    @test m.rounded.vmax <= 1e-7
    @test isfinite(m.pf.total)
    @test rounded(Dict("x"=>0.025))["x"] == TAP
end
