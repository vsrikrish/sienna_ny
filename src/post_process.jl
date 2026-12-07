function save_to_csv(cont, model_name, save_dir=".")
    for (name, df) in cont
        CSV.write(joinpath(save_dir, "$(name)_$(model_name).csv"), df)
    end
end


function export_results_csv(results, variable, stage, path)
    variables = variable
    aux_variables = PSI.read_realized_aux_variables(results)
    parameters = PSI.read_realized_parameters(results)
    duals = PSI.read_realized_duals(results)
    expressions = PSI.read_realized_expressions(results)

    save_to_csv(variables, stage, path)
    save_to_csv(parameters, stage, path)
    save_to_csv(duals, stage, path)
    save_to_csv(aux_variables, stage, path)
    save_to_csv(expressions, stage, path)
    return
end


###############################################################################
# Network flows, ties, interfaces, zonal shedding, CO2 and curtailment (options this fork adds to sienna_ny)
###############################################################################

# kg CO2 per MMBtu, EPA GHG Emission Factors Hub (2025 Hub, January 2025), Table 1 (stationary combustion), rows
# "Natural Gas", "Distillate Fuel Oil No. 2", "Kerosene", "Residual Fuel Oil No. 6" and, for coal, "Mixed (Electric
# Power Sector)". Hydrogen emits no CO2. The Shed_ units are not in thermal_units, so they have no CO2 rows.
const CO2_KG_PER_MMBTU = Dict(
    "Natural Gas" => 53.06, "NG" => 53.06,
    "Fuel Oil 2" => 73.96, "Kerosene" => 75.20, "Fuel Oil 6" => 75.10,
    "Coal" => 95.52, "hydrogen" => 0.0,
)

# One realized result in long form (DateTime, name, value), or nothing if the model did not produce it. A result
# indexed by time only (an interface slack) takes the last part of its key, the interface's name.
function _read_long(res, key)
    if key in PSI.list_variable_names(res)
        df = PSI.read_realized_variable(res, key)
    elseif key in PSI.list_expression_names(res)
        df = PSI.read_realized_expression(res, key)
    elseif key in PSI.list_aux_variable_names(res)
        df = PSI.read_realized_aux_variable(res, key)
    elseif key in PSI.list_parameter_names(res)
        df = PSI.read_realized_parameter(res, key)
    else
        return nothing
    end
    if !("name" in names(df))
        df[!, :name] .= last(split(key, "__"))
    end
    df[!, :name] = string.(df[!, :name])
    return df[!, [:DateTime, :name, :value]]
end

_hour_index(t) = Dates.value(Hour(t - first(TIMESTAMPS_2019))) + 1

# Longest run of consecutive true values.
function _longest_run(x)
    best, run = 0, 0
    for v in x
        run = v ? run + 1 : 0
        best = max(best, run)
    end
    return best
end

function _summary_row(label, mw)
    on = mw .> 1e-3
    return (zone=label, unserved_mwh=sum(mw), hours=count(on), peak_mw=isempty(mw) ? 0.0 : maximum(mw),
            longest_run_h=_longest_run(on))
end

"""
    export_network_flows(res, sys, path; kwargs...)

Write the network, shedding and CO2 outputs for the simulated hours (MW unless stated):
- `branches.csv`: every Line and Transformer2W with its buses, zones/areas, static rating, whether it has an hourly
  rating, and hours at its limit;
- `branch_flows.csv`: hourly flow on every branch, positive from its from-bus to its to-bus;
- `zone_flows.csv`: hourly net flow between each pair of zones/areas joined by a branch (NY zones and the ISONE,
  IESO, PJM and HQ areas), positive from the first-named to the second, summed over the branches between them;
- `ties.csv`: hourly import and export per Source with its zone and caps;
- `interfaces.csv`: hourly flow, limits and slack per TransmissionInterface;
- `unserved_by_zone.csv`: hourly load shed per NY load zone (sum of its Shed_<bus> units), and the PTDF reference-bus
  slack (unserved: SystemBalanceSlackUp; excess: SystemBalanceSlackDown), kept apart from the zones;
- `unserved_by_bus.csv`: hourly MW of each Shed_<bus> unit with its bus and zone, rows with shedding only;
- `unserved_summary.csv`: per zone and for the reference-bus slack, MWh, hours, peak MW and longest run of hours;
- `co2_by_unit.csv`: generation (MWh), fuel (MMBtu) and CO2 (t) per fossil or hydrogen unit;
- `co2_hourly_by_zone.csv`: hourly CO2 (t) per zone.

Keywords: `interface_ratio`, `line_ratio` (hourly rating ratios, as attached), `tie_caps` (hourly MW import/export
caps), `tie_static` (source, import_mw, export_mw: the caps ties.csv shows when `tie_caps` is nothing), `shed_units`
(from add_shed_units!), `load_zones` (NY zones with load), `thermal_units` (unit, zone, fuel, heat_rate, no_load;
MMBtu/MWh and MMBtu/h).
"""
function export_network_flows(res, sys, path; interface_ratio=nothing, line_ratio=nothing, tie_caps=nothing,
                              tie_static=nothing, shed_units=nothing, load_zones=String[], thermal_units=nothing)
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    zone_of_bus = Dict(PSY.get_number(b) => PSY.get_name(PSY.get_area(b)) for b in PSY.get_components(PSY.ACBus, sys))

    # --- branches and flows ---
    flows_long = vcat(filter(!isnothing, [_read_long(res, "PTDFBranchFlow__Line"),
                                          _read_long(res, "PTDFBranchFlow__Transformer2W")])...)
    flows = DataFrames.unstack(flows_long, :DateTime, :name, :value)
    sort!(flows, :DateTime)
    times = flows.DateTime
    hours = _hour_index.(times)
    pos = Dict(t => i for (i, t) in enumerate(times))
    CSV.write(joinpath(path, "branch_flows.csv"), flows)

    rows = []
    for T in (PSY.Line, PSY.Transformer2W), br in PSY.get_components(T, sys)
        name = PSY.get_name(br)
        arc = PSY.get_arc(br)
        f, t = PSY.get_number(arc.from), PSY.get_number(arc.to)
        rating = PSY.get_rating(br)
        unlimited = rating >= 99998.0
        hourly = line_ratio !== nothing && name in names(line_ratio)
        at_limit = 0
        if !unlimited && name in names(flows)
            limit = rating .* (hourly ? Float64.(line_ratio[hours, name]) : ones(length(hours)))
            at_limit = count(abs.(flows[!, name]) .>= 0.999 .* limit)
        end
        push!(rows, (branch=name, kind=string(nameof(T)), from_bus=f, to_bus=t, from_zone=zone_of_bus[f],
                     to_zone=zone_of_bus[t], rating_mw=unlimited ? missing : rating, hourly_rating=hourly,
                     hours_at_limit=at_limit))
    end
    branches = DataFrame(rows)
    CSV.write(joinpath(path, "branches.csv"), branches)

    zf = DataFrame(DateTime=times)
    for r in eachrow(branches)
        r.from_zone == r.to_zone && continue
        r.branch in names(flows) || continue
        a, b = sort([r.from_zone, r.to_zone])
        col = "$(a)->$(b)"
        sign = r.from_zone == a ? 1.0 : -1.0
        zf[!, col] = (col in names(zf) ? zf[!, col] : zeros(nrow(zf))) .+ sign .* flows[!, r.branch]
    end
    CSV.write(joinpath(path, "zone_flows.csv"), zf[!, vcat(["DateTime"], sort(setdiff(names(zf), ["DateTime"])))])

    # --- ties ---
    p_out = _read_long(res, "ActivePowerOutVariable__Source")
    p_in = _read_long(res, "ActivePowerInVariable__Source")
    if p_out !== nothing && p_in !== nothing
        ties = DataFrames.innerjoin(DataFrames.rename(p_out, :value => :import_mw), DataFrames.rename(p_in, :value => :export_mw),
                         on=[:DateTime, :name])
        DataFrames.rename!(ties, :name => :source)
        src = Dict(PSY.get_name(s) => s for s in PSY.get_components(PSY.Source, sys))
        ties.bus = [PSY.get_number(PSY.get_bus(src[s])) for s in ties.source]
        ties.zone = [zone_of_bus[b] for b in ties.bus]
        h = _hour_index.(ties.DateTime)
        if tie_caps === nothing
            st = Dict(r.source => r for r in eachrow(tie_static))
            ties.import_cap_mw = [st[s].import_mw for s in ties.source]
            ties.export_cap_mw = [st[s].export_mw for s in ties.source]
        else
            ties.import_cap_mw = [tie_caps[i, "$(s)_import"] for (i, s) in zip(h, ties.source)]
            ties.export_cap_mw = [tie_caps[i, "$(s)_export"] for (i, s) in zip(h, ties.source)]
        end
        sort!(ties, [:source, :DateTime])
        CSV.write(joinpath(path, "ties.csv"), ties[!, [:DateTime, :source, :bus, :zone, :import_mw, :export_mw,
                                                       :import_cap_mw, :export_cap_mw]])
    end

    # --- interfaces ---
    ifl = _read_long(res, "InterfaceTotalFlow__TransmissionInterface")
    if ifl !== nothing
        DataFrames.rename!(ifl, :name => :interface, :value => :flow_mw)
        slack = Dict{Tuple{Symbol, String, DateTime}, Float64}()
        for key in PSI.list_variable_names(res), (kind, dir) in (("InterfaceFlowSlackUp", :up), ("InterfaceFlowSlackDown", :dn))
            startswith(key, kind * "__TransmissionInterface") || continue
            for r in eachrow(_read_long(res, key))
                slack[(dir, r.name, r.DateTime)] = r.value
            end
        end
        h = _hour_index.(ifl.DateTime)
        ifc = Dict(PSY.get_name(i) => i for i in PSY.get_components(PSY.TransmissionInterface, sys))
        ratio(i, n) = (interface_ratio !== nothing && n in names(interface_ratio)) ? interface_ratio[i, n] : 1.0
        ifl.lb_mw = [PSY.get_active_power_flow_limits(ifc[n]).min * ratio(i, n) for (i, n) in zip(h, ifl.interface)]
        ifl.ub_mw = [PSY.get_active_power_flow_limits(ifc[n]).max * ratio(i, n) for (i, n) in zip(h, ifl.interface)]
        ifl.slack_up_mw = [get(slack, (:up, n, t), 0.0) for (n, t) in zip(ifl.interface, ifl.DateTime)]
        ifl.slack_down_mw = [get(slack, (:dn, n, t), 0.0) for (n, t) in zip(ifl.interface, ifl.DateTime)]
        sort!(ifl, [:interface, :DateTime])
        CSV.write(joinpath(path, "interfaces.csv"), ifl)
    end

    # --- zonal shedding and reference-bus slack ---
    thermal = _read_long(res, "ActivePowerVariable__ThermalStandard")
    byzone = DataFrame(DateTime=times)
    for z in sort(unique(string.(load_zones)))
        byzone[!, z] = zeros(length(times))
    end
    bybus = DataFrame(DateTime=DateTime[], unit=String[], bus=Int[], zone=String[], shed_mw=Float64[])
    if shed_units !== nothing && thermal !== nothing
        unit_info = Dict(r.unit => r for r in eachrow(shed_units))
        for r in eachrow(thermal)
            haskey(unit_info, r.name) || continue
            u = unit_info[r.name]
            z = string(u.zone)
            z in names(byzone) || (byzone[!, z] = zeros(length(times)))
            byzone[pos[r.DateTime], z] += r.value
            r.value > 1e-6 && push!(bybus, (r.DateTime, r.name, u.bus, z, r.value))
        end
    end
    for (key, col) in (("SystemBalanceSlackUp__System", "reference_bus_unserved_mw"),
                       ("SystemBalanceSlackDown__System", "reference_bus_excess_mw"))
        byzone[!, col] = zeros(length(times))
        s = _read_long(res, key)
        s === nothing && continue
        for r in eachrow(DataFrames.combine(DataFrames.groupby(s, :DateTime), :value => sum => :value))
            haskey(pos, r.DateTime) && (byzone[pos[r.DateTime], col] = r.value)
        end
    end
    CSV.write(joinpath(path, "unserved_by_zone.csv"), byzone)
    sort!(bybus, [:unit, :DateTime])
    CSV.write(joinpath(path, "unserved_by_bus.csv"), bybus)
    summary = DataFrame([_summary_row(c, byzone[!, c]) for c in names(byzone) if c != "DateTime"])
    CSV.write(joinpath(path, "unserved_summary.csv"), summary)

    # --- CO2 ---
    co2_unit = DataFrame(unit=String[], zone=String[], fuel=String[], generation_mwh=Float64[], fuel_mmbtu=Float64[],
                         co2_t=Float64[])
    co2_zone = DataFrame(DateTime=times)
    if thermal_units !== nothing && thermal !== nothing && nrow(thermal_units) > 0
        info = Dict(r.unit => r for r in eachrow(thermal_units))
        gen = filter(r -> haskey(info, r.name), thermal)
        for g in DataFrames.groupby(gen, :name)
            u = info[first(g.name)]
            factor = get(CO2_KG_PER_MMBTU, u.fuel, missing)
            ismissing(factor) && error("no CO2 factor for fuel $(u.fuel) ($(u.unit))")
            fuel = u.heat_rate .* g.value .+ u.no_load .* (g.value .> 1e-6)
            co2 = fuel .* factor ./ 1000
            push!(co2_unit, (u.unit, string(u.zone), u.fuel, sum(g.value), sum(fuel), sum(co2)))
            z = string(u.zone)
            z in names(co2_zone) || (co2_zone[!, z] = zeros(length(times)))
            for (t, c) in zip(g.DateTime, co2)
                co2_zone[pos[t], z] += c
            end
        end
    end
    CSV.write(joinpath(path, "co2_by_unit.csv"), sort!(co2_unit, :unit))
    CSV.write(joinpath(path, "co2_hourly_by_zone.csv"), co2_zone)

    zone_cols = [c for c in names(byzone) if !(c in ("DateTime", "reference_bus_unserved_mw", "reference_bus_excess_mw"))]
    shed_total = sum((sum(byzone[!, c]) for c in zone_cols); init=0.0)
    println("Network outputs in $(path): $(nrow(branches)) branches, $(ncol(zf) - 1) zone pairs; zonal shedding " *
            "$(round(shed_total; digits=1)) MWh; reference-bus unserved " *
            "$(round(sum(byzone.reference_bus_unserved_mw); digits=1)) MWh; CO2 $(round(sum(co2_unit.co2_t); digits=1)) t")
    return
end

_curtail_totals(g) = DataFrames.combine(g, :available_mw => sum => :available_mwh, :dispatched_mw => sum => :dispatched_mwh,
                                        :curtailed_mw => sum => :curtailed_mwh,
                                        :curtailed_mw => (x -> count(>(1e-3), x)) => :hours_curtailed)

"""
    export_curtailment(res, path; renewable_units, behind_meter=nothing)

Write the curtailment files for the simulated hours. Curtailment is available energy that the model did not use.

Wind, utility-scale solar (RenewableDispatch) and large hydro (HydroDispatch, run of river) are available up to the
hourly capacity factor times Pmax (PSI's ActivePowerTimeSeriesParameter); their curtailment is that minus their
dispatch. Distributed solar and small hydro are not dispatched: FULL_SIMULATION.jl subtracts them from the bus loads
before the optimization. In hours when they exceed a zone's gross load, every bus load in the zone is clamped at 0
and the excess is lost. `behind_meter` maps each zone to two 8760-hour MW vectors, `available` (the zone's distributed
solar and small hydro) and `dropped` (the part lost to the clamp); the rows built from it have type "behind_meter",
with dispatched = available - dropped.

- `curtailment_by_unit.csv`: per unit, type, zone, bus, Pmax (MW), available, dispatched and curtailed MWh, hours with
  curtailment and the curtailed share of available energy;
- `curtailment_hourly.csv`: hourly available, dispatched and curtailed MW per zone and type (wind, solar_upv, hydro,
  behind_meter);
- `curtailment_summary.csv`: per zone and type, totals of `curtailment_hourly.csv` (including behind_meter);
  `hours_curtailed` counts the hours in which more than 0.001 MW of that type was curtailed in the zone.

`renewable_units`: unit, type, zone, bus, pmax_mw for the wind, utility-scale solar and large hydro units.
"""
function export_curtailment(res, path; renewable_units, behind_meter=nothing)
    none = DataFrame(DateTime=DateTime[], name=String[], available_mw=Float64[], dispatched_mw=Float64[])
    parts = [(_read_long(res, "ActivePowerTimeSeriesParameter__$(T)"), _read_long(res, "ActivePowerVariable__$(T)"))
             for T in ("RenewableDispatch", "HydroDispatch")]
    d = reduce(vcat, [DataFrames.innerjoin(DataFrames.rename(a, :value => :available_mw),
                                           DataFrames.rename(v, :value => :dispatched_mw), on=[:DateTime, :name])
                      for (a, v) in parts if a !== nothing && v !== nothing]; init=none)
    info = Dict(r.unit => r for r in eachrow(renewable_units))
    d = filter(r -> haskey(info, r.name), d)
    d.curtailed_mw = max.(d.available_mw .- d.dispatched_mw, 0.0)
    d.type = [info[n].type for n in d.name]
    d.zone = [info[n].zone for n in d.name]

    by_unit = DataFrames.innerjoin(renewable_units,
                                   DataFrames.rename(_curtail_totals(DataFrames.groupby(d, :name)), :name => :unit), on=:unit)
    by_unit.curtailed_share = by_unit.curtailed_mwh ./ max.(by_unit.available_mwh, 1e-9)
    CSV.write(joinpath(path, "curtailment_by_unit.csv"), sort!(by_unit, [:type, :unit]))

    hourly = DataFrames.combine(DataFrames.groupby(d, [:DateTime, :zone, :type]), :available_mw => sum => :available_mw,
                                :dispatched_mw => sum => :dispatched_mw, :curtailed_mw => sum => :curtailed_mw)
    if behind_meter !== nothing
        for (z, bm) in behind_meter, t in sort(unique(d.DateTime))
            i = _hour_index(t)
            push!(hourly, (t, string(z), "behind_meter", bm.available[i], bm.available[i] - bm.dropped[i], bm.dropped[i]))
        end
    end
    sort!(hourly, [:type, :zone, :DateTime])
    CSV.write(joinpath(path, "curtailment_hourly.csv"), hourly)
    summary = _curtail_totals(DataFrames.groupby(hourly, [:zone, :type]))
    summary.curtailed_share = summary.curtailed_mwh ./ max.(summary.available_mwh, 1e-9)
    CSV.write(joinpath(path, "curtailment_summary.csv"), sort!(summary, [:type, :zone]))

    by_type = _curtail_totals(DataFrames.groupby(hourly, :type))
    println("Curtailment (MWh curtailed of available): " *
            join(["$(r.type) $(round(r.curtailed_mwh; digits=1)) of $(round(r.available_mwh; digits=1))"
                  for r in eachrow(by_type)], "; "))
    return
end
