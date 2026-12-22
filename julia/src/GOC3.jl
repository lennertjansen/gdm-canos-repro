module GOC3

using JSON

export Branch, read_scenario, terminal_power, diagnose, initial_state, equipment_counts

"""A pi branch in per unit. The complex tap is on the from side."""
struct Branch
    uid::String
    from::Int
    to::Int
    series::ComplexF64
    shunt_from::ComplexF64
    shunt_to::ComplexF64
    tap::ComplexF64
    rating::Float64
    online::Bool
end

function Branch(row, index)
    status = row["initial_status"]
    tm = get(status, "tm", 1.0)
    rating = row["mva_ub_nom"]
    z = complex(row["r"], row["x"])
    tm > 0 && rating > 0 && !iszero(z) || error("Invalid branch $(row["uid"])")
    charging = im * row["b"] / 2
    extra(side) = row["additional_shunt"] == 1 ?
        complex(row["g_" * side], row["b_" * side]) : 0im
    return Branch(
        row["uid"], index[row["fr_bus"]], index[row["to_bus"]], inv(z),
        charging + extra("fr"), charging + extra("to"),
        tm * cis(get(status, "ta", 0.0)), rating, status["on_status"],
    )
end

function index_by_uid(rows)
    index = Dict(row["uid"] => i for (i, row) in enumerate(rows))
    length(index) == length(rows) || error("Duplicate uid")
    return index
end

"""Read the static AC grid and join device time series by uid, retaining every period."""
function read_scenario(path)
    raw = JSON.parsefile(path)
    net = raw["network"]
    ts = raw["time_series_input"]
    isempty(net["dc_line"]) || error("DC lines require a separate injection model")
    index = index_by_uid(net["bus"])
    buses = map(net["bus"]) do b
        s = b["initial_status"]
        (; uid=b["uid"], vmin=b["vm_lb"], vmax=b["vm_ub"],
           voltage=s["vm"] * cis(s["va"]))
    end
    shunt = zeros(ComplexF64, length(buses))
    for row in net["shunt"]
        step = row["initial_status"]["step"]
        shunt[index[row["bus"]]] += step * complex(row["gs"], row["bs"])
    end

    periods = ts["general"]["time_periods"]
    profiles = ts["simple_dispatchable_device"]
    by_uid = index_by_uid(profiles)
    rows = net["simple_dispatchable_device"]
    keys(index_by_uid(rows)) == keys(by_uid) || error("Device time series mismatch")
    devices = map(rows) do row
        kind = row["device_type"]
        kind in ("producer", "consumer") || error("Unexpected device type $kind")
        profile = profiles[by_uid[row["uid"]]]
        for k in ("p_lb", "p_ub", "q_lb", "q_ub", "on_status_lb", "on_status_ub", "cost")
            length(profile[k]) == periods || error("Invalid $k length for $(row["uid"])")
        end
        s = row["initial_status"]
        (; uid=row["uid"], bus=index[row["bus"]], producer=kind == "producer",
           power=complex(s["p"], s["q"]), parameters=row, profile)
    end
    lines = [Branch(r, index) for r in net["ac_line"]]
    transformers = [Branch(r, index) for r in net["two_winding_transformer"]]
    return (; base_mva=net["general"]["base_norm_mva"], periods, buses, shunt,
            lines, transformers, devices)
end

function equipment_counts(grid)
    generators = count(d -> d.producer, grid.devices)
    return (; buses=length(grid.buses), lines=length(grid.lines),
            transformers=length(grid.transformers), generators,
            loads=length(grid.devices) - generators)
end

"""Complex power entering a branch at each terminal, including local charging."""
function terminal_power(b::Branch, v_from, v_to)
    b.online || return (0.0im, 0.0im)
    v = v_from / b.tap
    current = b.series * (v - v_to)
    return (v * conj(current + b.shunt_from * v),
            v_to * conj(-current + b.shunt_to * v_to))
end

"""Diagnose the supplied initial state without assuming it is an AC OPF solution."""
function initial_state(grid)
    return diagnose(grid, [b.voltage for b in grid.buses], [d.power for d in grid.devices])
end

function diagnose(grid, voltage, power)
    mismatch = abs2.(voltage) .* conj.(grid.shunt)
    for i in eachindex(grid.devices, power)
        d, s = grid.devices[i], power[i]
        mismatch[d.bus] -= d.producer ? s : -s
    end
    function peak_loading(branches)
        peak = 0.0
        for b in branches
            sf, st = terminal_power(b, voltage[b.from], voltage[b.to])
            mismatch[b.from] += sf
            mismatch[b.to] += st
            peak = max(peak, max(abs(sf), abs(st)) / b.rating)
        end
        return peak
    end
    lines = peak_loading(grid.lines)
    transformers = peak_loading(grid.transformers)
    return (; lines, transformers, mismatch)
end

end
