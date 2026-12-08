# Options this fork adds to sienna_ny, each a key in simulation.json. With a key missing, the model is upstream
# sienna_ny's.
#
#   (defaults marked *)
#   transmission_ratings      "static"* | "dynamic" hourly ratios from preprocessing/make_ratings.py:
#                             interface_ratings_<year>.csv scales the limits of IF_1..IF_11 and line_ratings_<year>.csv
#                             the ratings of the lines that have their own rating (three border lines; both files in
#                             TIMESERIES_DIR)
#   tie_limits                "static"* | "hourly"  hourly import and export caps per Source from
#                             tie_limits_<year>.csv in TIMESERIES_DIR (MW columns <Source>_import, <Source>_export)
#   internal_interface_slack  true* | false         false makes IF_1..IF_11 hard limits (corridors keep slack)
#   interface_penalty         $/MWh                 cost of an interface slack. Unset: load_shed_penalty applied to a
#                             per-unit slack, i.e. load_shed_penalty / base_power $/MWh
#   zonal_shedding            true | false*         a Shed_<bus> unit at every load bus, cost load_shed_penalty $/MWh
#   thermal_formulation       "basic_dispatch"* | "dispatch_no_min" | "basic_uc"
#   source_reservation        true* | false         ImportExportSourceModel's binary that stops a Source importing
#                             and exporting in the same hour
#   solver                    "gurobi"* | "highs"; mip_gap (1e-2), time_limit (10000 s), threads (solver default)
#   start_step, max_steps     a window of the year: steps start_step (1) .. start_step + max_steps - 1
#   price_duals               true | false*         record balance, branch and interface duals and write ptdf.csv and
#                             interface_branches.csv
#   export_price              $/MWh (0.01)          what an export earns; imports cost interconnect_prices (one price
#                             per neighboring system)

const THERMAL_FORMULATIONS = Dict(
    "basic_dispatch" => ThermalBasicDispatch,      # holds every unit at or above Pmin in every hour
    "dispatch_no_min" => ThermalDispatchNoMin,     # continuous, 0 to Pmax
    "basic_uc" => ThermalBasicUnitCommitment,      # on/off binaries, Pmin when on
)

is_corridor(name) = endswith(name, "_corridor")

function read_hourly_csv(path)
    isfile(path) || error("missing input $path")
    df = CSV.read(path, DataFrame)
    nrow(df) == length(TIMESTAMPS_2019) ||
        error("$path has $(nrow(df)) rows; expected $(length(TIMESTAMPS_2019)) (sienna_ny's 2019 calendar)")
    "datetime" in names(df) && DataFrames.select!(df, DataFrames.Not("datetime"))
    return df
end

_ts(name, values) = PSY.SingleTimeSeries(name, TimeArray(TIMESTAMPS_2019, Float64.(values)); scaling_factor_multiplier=nothing)

"""
    attach_interface_ratings!(sys, file, internal_names)

Attach the hourly derating of the internal interfaces, as fractions of their static limits. The same ratio scales both
directions. An interface without a column keeps ratio 1 (it still needs the series: VariableMaxInterfaceFlow is
applied to every internal interface).
"""
function attach_interface_ratings!(sys, file, internal_names)
    df = read_hourly_csv(file)
    for name in internal_names
        iface = PSY.get_component(PSY.TransmissionInterface, sys, name)
        if name in names(df)
            ratio = Float64.(df[!, name])
        else
            @warn "No column for $name in $file: its limits stay static"
            ratio = ones(length(TIMESTAMPS_2019))
        end
        all(0.0 .<= ratio .<= 1.0) || error("$name ratings in $file must lie in [0, 1]")
        PSY.add_time_series!(sys, iface, _ts("max_active_power_flow_limit", ratio))
        PSY.add_time_series!(sys, iface, _ts("min_active_power_flow_limit", ratio))
        println("  $name: rating ratio min $(round(minimum(ratio); digits=3)), mean $(round(sum(ratio) / length(ratio); digits=3))")
    end
    return
end

"""
    attach_line_ratings!(sys, file)

Attach the hourly derating of individual Lines ("dynamic_line_ratings", a fraction of the static rating).
"""
function attach_line_ratings!(sys, file)
    df = read_hourly_csv(file)
    for name in names(df)
        line = PSY.get_component(PSY.Line, sys, name)
        line === nothing && error("$file has a column for $name, which is not a Line in the system")
        ratio = Float64.(df[!, name])
        all(0.0 .<= ratio .<= 1.0) || error("$name ratings in $file must lie in [0, 1]")
        PSY.add_time_series!(sys, line, _ts("dynamic_line_ratings", ratio))
    end
    println("  Dynamic ratings on $(ncol(df)) lines")
    return
end

"""
    attach_tie_limits!(sys, file, static)

Attach hourly import and export caps per Source from `file` (MW columns <Source>_import and <Source>_export),
checked against the static caps in `static` (columns source, import_mw, export_mw: the interconnect table).

PSI multiplies both series by the Source's `active_power_limits.max`, so they are stored as fractions of it. In
FULL_SIMULATION.jl that field is given in MW on a 100 MVA device base, so it reads as 100 x the MW cap; the static
caps are enforced by the offer curves' breakpoints ([0, import_mw], [0, export_mw]). Dividing by the field itself
gives the hourly caps in MW whatever value the field holds.
"""
function attach_tie_limits!(sys, file, static)
    df = read_hourly_csv(file)
    caps = Dict(r.source => r for r in eachrow(static))
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    for src in PSY.get_components(PSY.Source, sys)
        name = PSY.get_name(src)
        cols = ("$(name)_import", "$(name)_export")
        all(c -> c in names(df), cols) || error("$file has no columns $(cols) for $name")
        multiplier = PSY.get_active_power_limits(src).max     # natural units, the same field PSI multiplies by
        imp, exp_ = Float64.(df[!, cols[1]]), Float64.(df[!, cols[2]])
        s = caps[name]
        (all(0.0 .<= imp .<= s.import_mw + 1e-6) && all(0.0 .<= exp_ .<= s.export_mw + 1e-6)) ||
            error("$name caps in $file must lie within its static limits [0, $(s.import_mw)] and [0, $(s.export_mw)] MW")
        PSY.add_time_series!(sys, src, _ts("max_active_power_out", imp ./ multiplier))
        PSY.add_time_series!(sys, src, _ts("max_active_power_in", exp_ ./ multiplier))
        println("  $name: mean import cap $(round(sum(imp) / length(imp); digits=1)) of $(s.import_mw) MW, " *
                "mean export cap $(round(sum(exp_) / length(exp_); digits=1)) of $(s.export_mw) MW")
    end
    return
end

"""
    add_shed_units!(sys, bus_load, bus_zone, penalty)

Add a Shed_<bus> unit at each load bus: 0 to the bus's peak load, linear cost `penalty` \$/MWh, no ramp limit. With
hard interfaces, load in a load pocket (NYC, Long Island) can only go unserved at its own buses: the network slack
that PSI adds sits at the PTDF reference bus, and its injection would have to cross the same binding interface.
Returns a table of the units.
"""
function add_shed_units!(sys, bus_load, bus_zone, penalty)
    PSY.set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)
    rows = DataFrame(unit=String[], bus=Int[], zone=String[], peak_load_mw=Float64[])
    for b in sort(collect(keys(bus_load)))
        peak = maximum(bus_load[b])
        peak > 0 || continue
        bus = first(PSY.get_components(x -> PSY.get_number(x) == b, PSY.ACBus, sys))
        name = "Shed_$(b)"
        unit = PSY.ThermalStandard(;
            name=name, available=true, status=true, bus=bus,
            active_power=0.0, reactive_power=0.0,
            rating=peak / base_power,
            active_power_limits=(min=0.0, max=peak / base_power),
            reactive_power_limits=nothing, ramp_limits=nothing,
            operation_cost=PSY.ThermalGenerationCost(;
                variable=PSY.CostCurve(PSY.LinearCurve(Float64(penalty))),
                fixed=0.0, start_up=0.0, shut_down=0.0),
            base_power=base_power, time_limits=nothing,
            prime_mover_type=PSY.PrimeMovers.OT, fuel=PSY.ThermalFuels.OTHER,
            time_at_status=999.0,
        )
        PSY.add_component!(sys, unit)
        push!(rows, (name, b, bus_zone[b], peak))
    end
    println("  Added $(nrow(rows)) zonal shedding units at $(penalty) \$/MWh")
    return rows
end

"""
    set_interface_models!(template, sys; dynamic, internal_slack, duals)

Set one ServiceModel per interface. Internal interfaces (IF_1..IF_11) are VariableMaxInterfaceFlow when their ratings
vary by hour, with or without slack; the import corridors (IF_<area>_corridor) keep ConstantMaxInterfaceFlow with
slack.
"""
function set_interface_models!(template, sys; dynamic::Bool, internal_slack::Bool, duals::Bool)
    for iface in PSY.get_components(PSY.TransmissionInterface, sys)
        name = PSY.get_name(iface)
        corridor = is_corridor(name)
        formulation = (dynamic && !corridor) ? VariableMaxInterfaceFlow : ConstantMaxInterfaceFlow
        set_service_model!(template, ServiceModel(PSY.TransmissionInterface, formulation, name;
            use_slacks=corridor || internal_slack,
            duals=duals ? [InterfaceFlowLimit] : DataType[]))
    end
    return
end

# PSI 0.33.5 bug: with VariableMaxInterfaceFlow, each named ServiceModel's argument stage adds the limit parameters
# for every available TransmissionInterface rather than its own, so a second interface throws "... is already
# stored", and corridors without the series fail the "Not all TransmissionInterfaces devices have time series"
# check. This method is the same as PSI's except that it adds parameters only for the model's own interface. It is
# more specific than PSI's (PTDF network models only), so PSI's method still serves other network models.
function PSI.construct_service!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    ::PSI.ArgumentConstructStage,
    model::PSI.ServiceModel{PSY.TransmissionInterface, PSI.VariableMaxInterfaceFlow},
    devices_template::Dict{Symbol, PSI.DeviceModel},
    incompatible_device_types::Set{<:DataType},
    network_model::PSI.NetworkModel{<:PSI.AbstractPTDFModel},
)
    interfaces = PSI.get_available_components(model, sys)
    name = PSI.get_service_name(model)
    interface = PSY.get_component(PSY.TransmissionInterface, sys, name)
    if PSI.get_use_slacks(model)
        @assert PSY.get_available(interface)
        PSI.transmission_interface_slacks!(container, interface)
    end
    PSI.lazy_container_addition!(
        container,
        PSI.InterfaceTotalFlow(),
        PSY.TransmissionInterface,
        PSY.get_name.(interfaces),
        PSI.get_time_steps(container),
    )
    ts_names = unique(PSY.get_name.(PSY.get_time_series_keys(interface)))
    for ts in ("min_active_power_flow_limit", "max_active_power_flow_limit")
        ts in ts_names || error("TransmissionInterface $name has no time series $ts (VariableMaxInterfaceFlow)")
    end
    PSI.add_parameters!(container, PSI.MinInterfaceFlowLimitParameter, interface, model)
    PSI.add_parameters!(container, PSI.MaxInterfaceFlowLimitParameter, interface, model)
    PSI.add_feedforward_arguments!(container, model, interface)
    return
end

# PSI 0.33.5 bug: interface limits (InterfaceFlowLimit) and PTDF branch limits (FlowRateConstraint) are stored in
# constraint containers keyed "ub" and "lb", but PSI makes their dual containers with no key (and, for an interface,
# passes all interfaces where it expects one), so requesting these duals fails. These methods make each dual
# container with the same key and axes as its constraint container; PSI's generic dual computation then fills them.
# Results: InterfaceFlowLimit__TransmissionInterface__ub/lb and FlowRateConstraint__Line/Transformer2W__ub/lb.
function _add_duals_like_constraints!(container, ::Type{C}, ::Type{T}) where {C, T}
    duals = PSI.get_duals(container)
    constraints = PSI.get_constraints(container)
    for meta in ("ub", "lb")
        key = PSI.ConstraintKey(C, T, meta)
        (haskey(duals, key) || !haskey(constraints, key)) && continue
        PSI.add_dual_container!(container, C, T, axes(constraints[key])...; meta=meta)
    end
    return
end

function PSI.add_constraint_dual!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    model::PSI.ServiceModel{PSY.TransmissionInterface, D},
) where {D <: Union{PSI.ConstantMaxInterfaceFlow, PSI.VariableMaxInterfaceFlow}}
    for c in PSI.get_duals(model)
        _add_duals_like_constraints!(container, c, PSY.TransmissionInterface)
    end
    return
end

function PSI.add_constraint_dual!(
    container::PSI.OptimizationContainer,
    sys::PSY.System,
    model::PSI.DeviceModel{T, PSI.StaticBranch},
) where {T <: PSY.ACTransmission}
    for c in PSI.get_duals(model)
        _add_duals_like_constraints!(container, c, T)
    end
    return
end

"""
    write_price_inputs(ptdf, sys, dir)

Write the inputs for nodal prices (scripts/nodal_prices.py) to `dir`: `ptdf.csv`, the PTDF of every branch (rows) for
every bus (columns: bus numbers), and `interface_branches.csv`, each interface's branches and directions.
"""
function write_price_inputs(ptdf, sys, dir)
    buses = sort(PSY.get_number.(PSY.get_components(PSY.ACBus, sys)))
    branches = vcat(collect(PSY.get_components(PSY.Line, sys)), collect(PSY.get_components(PSY.Transformer2W, sys)))
    df = DataFrame(branch=PSY.get_name.(branches))
    for b in buses
        df[!, string(b)] = [ptdf[PSY.get_name(br), b] for br in branches]
    end
    CSV.write(joinpath(dir, "ptdf.csv"), df)
    rows = DataFrame(interface=String[], branch=String[], direction=Float64[])
    for iface in PSY.get_components(PSY.TransmissionInterface, sys), (br, d) in PSY.get_direction_mapping(iface)
        push!(rows, (PSY.get_name(iface), br, Float64(d)))
    end
    CSV.write(joinpath(dir, "interface_branches.csv"), rows)
    return
end
