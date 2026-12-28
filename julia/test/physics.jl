# Export AC states for the independent PyTorch implementation.
using JSON
include("../src/GOC3.jl")
include("../src/Dispatch.jl")
using .GOC3, .Dispatch

xy(z) = [real(z), imag(z)]
function reference(path, sites, angles, scale, slack)
    g = control_grid(read_scenario(joinpath("data/goc3/E1/D1", path)),
                     Dict(zip(sites, angles)); scale)
    points = [Dispatch.operating_point(d, 1) for d in g.devices]
    result = market_dispatch(g, points; caps=fill(1.45, length(g.lines)))
    ref = only(d.bus for d in g.devices if d.uid == slack)
    v = result.voltage .* cis(-angle(result.voltage[ref]))
    flow = [terminal_power(b, v[b.from], v[b.to]) for b in vcat(g.lines, g.transformers)]
    return (; path, sites, angles, scale, reference=g.buses[ref].uid,
            voltage=xy.(v), power=xy.(result.power), forward=xy.(first.(flow)),
            reverse=xy.(last.(flow)), excess=metrics(g,result).excess,
            qmin=[a.qmin for a in points], qmax=[a.qmax for a in points])
end

rows = [
    reference("C3E1N00037D1/scenario_114.json", ["xfr_00","xfr_12"],
              [0.01875, -0.0375], 0.079*0.8, "sd_04"),
    reference("C3E1N00600D1/scenario_130.json", ["xfr_048","xfr_064"],
              [0.01875, -0.0375], 0.104*0.8, "sd_017"),
]
write(only(ARGS), JSON.json(rows))
