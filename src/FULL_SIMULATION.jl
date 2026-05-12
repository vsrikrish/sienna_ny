# src/run_year.jl
using CSV, DataFrames, Dates, JSON, Statistics, TimeSeries
using InfrastructureSystems, PowerSystems, PowerSimulations
using JuMP, Gurobi, StorageSystemsSimulations, HydroPowerSimulations

const PSY = PowerSystems
const PSI = PowerSimulations
const IS  = InfrastructureSystems

ENV["SIENNA_RANDOM_SEED"] = "12345"

include(joinpath(@__DIR__, "parsing_utils.jl"))
include(joinpath(@__DIR__, "post_process.jl"))


function add_reserves(sys; reg_frac=0.05, spin_frac=0.10)
    PSY.set_units_base_system!(sys, UnitSystem.NATURAL_UNITS)

    # --- Reg_Up: 5% of gross load ---
    loads = collect(get_components(StandardLoad, sys))
    ts_ts = get_time_series_timestamps(SingleTimeSeries, loads[1], "max_active_power")
    reg_ts = sum(get_time_series_values(SingleTimeSeries, l, "max_active_power") for l in loads) .* reg_frac

    reg = PSY.VariableReserve{ReserveUp}(
        name="Reg_Up", available=true, time_frame=60,
        requirement=maximum(reg_ts)/100,
        deployed_fraction=0.0, max_participation_factor=0.5,
        max_output_fraction=0.5, sustained_time=3600.0)
    
    add_service!(sys, reg, get_components(x -> !(x isa StaticLoad) && !(x isa PSY.Source),
                                          StaticInjection, sys))
    #add_service!(sys, reg, get_components(x -> x isa ThermalGen, StaticInjection, sys))

    
    add_time_series!(sys, reg,
        SingleTimeSeries("requirement", TimeArray(ts_ts, reg_ts ./ maximum(reg_ts)),
                         scaling_factor_multiplier=get_requirement))

    # --- Flex_Up: 10% of available renewable output ---
    rens = collect(get_components(x -> get_available(x), PSY.RenewableGen, sys))
    if !isempty(rens)
        spin_ts = sum(get_time_series_values(SingleTimeSeries, r, "max_active_power") for r in rens) .* spin_frac
        spin = PSY.VariableReserve{ReserveUp}(
            name="Flex_Up", available=true, time_frame=60.0,
            requirement=maximum(spin_ts)/100,
            deployed_fraction=0.0, max_participation_factor=0.5,
            max_output_fraction=1.0, sustained_time=3600.0)
        add_service!(sys, spin, get_components(x -> !(x isa StaticLoad) && !(x isa RenewableGen) && !(x isa PSY.Source),
                                               StaticInjection, sys))
        #add_service!(sys, spin, get_components(x -> x isa ThermalGen, StaticInjection, sys))

        add_time_series!(sys, spin,
            SingleTimeSeries("requirement", TimeArray(ts_ts, spin_ts ./ maximum(spin_ts)),
                             scaling_factor_multiplier=get_requirement))
    end

    PSY.set_units_base_system!(sys, UnitSystem.SYSTEM_BASE)
    return sys
end

###############################################################################
# Load configuration
###############################################################################
config_path = length(ARGS) >= 1 ? ARGS[1] : joinpath(ENV["RUN_DIR"], "simulation.json")
config = JSON.parsefile(config_path)

climate_scenario   = ENV["CLIMATE_SCENARIO"]
base_power         = Float64(config["base_power"])
fuel_price_file = joinpath(ENV["PROJECT_DIR"], config["fuel_price_file"])
load_shed_penalty = config["load_shed_penalty"]
# sim_year passed as second argument from run_simulation.sh
length(ARGS) >= 2 || error("Usage: julia FULL_SIMULATION.jl <config_path> <sim_year>")
sim_year = parse(Int, ARGS[2])
println("Processing year: $(sim_year)")

###############################################################################
# Load static data (same across all years)
###############################################################################
output_dir = ENV["OUTPUT_DIR"]
run_name = ENV["RUN_NAME"]
horizon    = config["horizon"]
interval   = config["interval"]


grid_dir = joinpath(ENV["RUN_DIR"], "config", "grid")
df_bus      = CSV.read(joinpath(grid_dir, "bus_config.csv"), DataFrame)
df_branch   = CSV.read(joinpath(grid_dir, "branch_config.csv"), DataFrame)
df_hvdc     = CSV.read(joinpath(grid_dir, "hvdc_config.csv"), DataFrame)
df_iflim    = CSV.read(joinpath(grid_dir, "interfaceflow_limits.csv"), DataFrame)
df_ifmap    = CSV.read(joinpath(grid_dir, "interfaceflow_mapping.csv"), DataFrame)

gen_dir = joinpath(ENV["RUN_DIR"], "config", "gen")
df_thermal  = CSV.read(joinpath(gen_dir, "thermal_config.csv"), DataFrame)
df_nuclear  = CSV.read(joinpath(gen_dir, "nuclear_config.csv"), DataFrame)
df_hydro    = CSV.read(joinpath(gen_dir, "hydro_config.csv"),   DataFrame)
df_storage  = CSV.read(joinpath(gen_dir, "storage_config.csv"), DataFrame)
df_wind       = CSV.read(joinpath(gen_dir, "wind_config.csv"),      DataFrame)
df_solar_upv  = CSV.read(joinpath(gen_dir, "solar_upv_config.csv"), DataFrame)
df_solar_dpv = CSV.read(joinpath(gen_dir, "solar_dpv_config.csv"), DataFrame)

df_hydrogen  = CSV.read(joinpath(gen_dir, "hydrogen_config.csv"), DataFrame)
df_pump  = CSV.read(joinpath(gen_dir, "pumped_config.csv"), DataFrame)


# Fuel prices (fixed year, expanded to hourly)
fuel_cost_raw = CSV.read(fuel_price_file, DataFrame)
hourly_fuelcost = repeat(fuel_cost_raw, inner=168)
fuel_ts_start = DateTime("2019-01-01T00:00:00")
fuel_ts_range = fuel_ts_start:Hour(1):(fuel_ts_start + Hour(8759))
hourly_fuelcost = hourly_fuelcost[1:length(fuel_ts_range), :]
hourly_fuelcost.TimeStamp = collect(fuel_ts_range)

pm_mapping = Dict(
    "Combustion Turbine" => PrimeMovers.CT,
    "Combined Cycle"     => PrimeMovers.CC,
    "Internal Combustion"=> PrimeMovers.IC,
    "Steam Turbine"      => PrimeMovers.ST,
    "Jet Engine"         => PrimeMovers.GT,
)
fuel_mapping = Dict(
    "Kerosene"    => ThermalFuels.DISTILLATE_FUEL_OIL,
    "Natural Gas" => ThermalFuels.NATURAL_GAS,
    "Fuel Oil 2"  => ThermalFuels.DISTILLATE_FUEL_OIL,
    "Coal"        => ThermalFuels.COAL,
    "Fuel Oil 6"  => ThermalFuels.RESIDUAL_FUEL_OIL,
    "NG"          => ThermalFuels.NATURAL_GAS,
)

###############################################################################
# Build static grid (buses, branches, generators — no time series)
###############################################################################
println("Building static grid...")
sys = PSY.System(base_power)
set_units_base_system!(sys, PSY.UnitSystem.NATURAL_UNITS)

# Zones
zone_list = unique(df_bus[!, "zone"])
for zone in zone_list
    PSY.add_component!(sys, PSY.Area(zone, 0.0, 0.0))
end

# Buses
for (_, bus) in enumerate(eachrow(df_bus))
    number = bus.busIdx
    name = bus.name * "_" * string(bus.Vn)
    area = get_component(PSY.Area, sys, bus.zone)
    _build_bus(sys, number, name, bus.busType, bus.a0, bus.v0,
               (min=bus.vmin, max=bus.vmax), bus.Vn, area)
end

# Transmission lines and transformers
br_name_list = Set()
for (_, br) in enumerate(eachrow(df_branch))
    from_bus = first(get_components(x -> PSY.get_number(x) == br.from, Bus, sys))
    to_bus   = first(get_components(x -> PSY.get_number(x) == br.to,   Bus, sys))
    name = string(br.from) * "-" * string(br.to)
    if name in br_name_list
        name = name * "~2"
    end
    push!(br_name_list, name)
    rating = br.rating_A != 0.0 ? br.rating_A : 99999.0
    if PSY.get_base_voltage(from_bus) == PSY.get_base_voltage(to_bus)
        _build_lines(sys; frombus=from_bus, tobus=to_bus, name=name, r=br.r, x=br.x, b=br.b, rating=rating)
    else
        _build_transformers(sys; frombus=from_bus, tobus=to_bus, name=name, r=br.r, x=br.x, b=br.b, rating=rating)
    end
end

# HVDC
#for (_, hvdc) in enumerate(eachrow(df_hvdc))
#    from_bus = first(get_components(x -> PSY.get_number(x) == hvdc.from_bus, Bus, sys))
#    to_bus   = first(get_components(x -> PSY.get_number(x) == hvdc.to_bus,   Bus, sys))
#    _build_hvdc(sys; frombus=from_bus, tobus=to_bus, name=hvdc.name, r=0.0, x=0.0, b=0.0, rating=hvdc.Pmax)
#end

# Interface flow limits (internal NYISO interfaces)
for idx = 1:nrow(df_iflim)
    name = "IF_" * string(idx)
    rating_lb  = df_iflim[df_iflim.index.==Int(idx), :rating_lb][1]
    rating_ub  = df_iflim[df_iflim.index.==Int(idx), :rating_ub][1]
    setoflines = df_ifmap[df_ifmap.index.==Int(idx), :mapping]
    signofline = float(df_ifmap[df_ifmap.index.==Int(idx), :sign])
    ifdict = Dict(zip(string.(setoflines), signofline))
    _build_interface_flow(sys; name, rating_lb, rating_ub, ifdict)
end

# --- External interconnects (sources + corridor interface caps) ---
df_ext = CSV.read(joinpath(grid_dir, "external_interconnects.csv"), DataFrame)

# Per-row Source components (injection caps at each bus)
for ic in eachrow(df_ext)
    bus = first(get_components(x -> PSY.get_number(x) == ic.bus_id, Bus, sys))
    price = config["interconnect_prices"][ic.interface]

    import_mw =  ic.if_max_mw
    #REMOVING EXPORTS ENTERELY
    export_mw = -ic.if_min_mw

    import_curve = PSY.CostCurve(
        value_curve=PSY.PiecewiseIncrementalCurve(0.0, [0.0, import_mw], [max(price, 0.0)])
    )
    export_curve = PSY.CostCurve(
        #value_curve=PSY.PiecewiseIncrementalCurve(0.0, [0.0, export_mw], [max(price, 0.0)])
        value_curve=PSY.PiecewiseIncrementalCurve(0.0, [0.0, export_mw], [0.01])
    )

    op_cost = PSY.ImportExportCost(;
        import_offer_curves=import_curve,
        export_offer_curves=export_curve,
    )


    source = PSY.Source(;
        name="Source_$(ic.name)_$(ic.bus_id)",
        available=true, bus=bus,
        active_power=0.0, reactive_power=0.0,
        active_power_limits=(min=-export_mw, max=import_mw),
        reactive_power_limits=nothing,
        R_th=0.0, X_th=0.0001, base_power=100.0,
        operation_cost=op_cost,
    )
    PSY.add_component!(sys, source)
    println("  Added Source_$(ic.name)_$(ic.bus_id): import=$(import_mw) MW, export=$(export_mw) MW")
end

# Aggregate corridor TransmissionInterface per unique `interface` (sum of per-row limits,
# union of border_branches). Skip interfaces without border_branches (HQ).
iface_branches = Dict{String, Set{String}}()
iface_ub = Dict{String, Float64}()
iface_lb = Dict{String, Float64}()
for ic in eachrow(df_ext)
    ismissing(ic.border_branches) && continue
    isempty(strip(String(ic.border_branches))) && continue
    branches = strip.(split(String(ic.border_branches), ","))
    iface_branches[ic.interface] = union(get(iface_branches, ic.interface, Set{String}()), Set(branches))
    iface_ub[ic.interface] = get(iface_ub, ic.interface, 0.0) + ic.if_max_mw
    iface_lb[ic.interface] = get(iface_lb, ic.interface, 0.0) + ic.if_min_mw
end
for (iface, branches) in iface_branches
    _build_interface_flow(sys;
        name="IF_$(iface)_corridor",
        rating_lb=iface_lb[iface],
        rating_ub=iface_ub[iface],
        ifdict=Dict(b => 1.0 for b in branches),
    )
    println("  Added IF_$(iface)_corridor: [$(iface_lb[iface]), $(iface_ub[iface])] MW over $(length(branches)) branches")
end


# Set violation penalty on all interfaces so slacks are not free
for iface in PSY.get_components(PSY.TransmissionInterface, sys)
    PSY.set_violation_penalty!(iface, load_shed_penalty)
end
println("Set violation_penalty=$(load_shed_penalty) on $(length(collect(PSY.get_components(PSY.TransmissionInterface, sys)))) interfaces")

# Thermal generators (no time series yet)
println("Building thermal generators...")
for gen in eachrow(df_thermal)
    bus = first(get_components(x -> PSY.get_number(x) == gen.bus_id, Bus, sys))
    heat_rate, fuel_cost_ts = _add_fuel_cost(
        gen.HeatRateLM_1, gen.HeatRateLM_0, gen.zone, gen.FuelType, gen.Pmin, hourly_fuelcost)
    pm   = get(pm_mapping, gen.UnitType, PrimeMovers.ST)
    fuel = fuel_mapping[gen.FuelType]
    ramp_rate = gen.maxRamp10 / 10.0

    _add_thermal(sys, bus,
        name=gen.Name, fuel=fuel, heat_rate=heat_rate,
        fuel_cost_ts=fuel_cost_ts, pmin=gen.Pmin, pmax=gen.Pmax,
        ramp_rate=ramp_rate, pm=pm)
end
println("  Added $(nrow(df_thermal)) thermal generators")


# --- Large hydro: build + attach TS ---
println("Building large hydro generators...")
hydro_ts_file = joinpath(ENV["TIMESERIES_DIR"], "hydro_$(sim_year).csv")
hydro_ts = CSV.read(hydro_ts_file, DataFrame)
df_hydro_large = filter(row -> !row.is_small, df_hydro)

for hy in eachrow(df_hydro_large)
    bus = first(get_components(x -> PSY.get_number(x) == hy.bus_id, Bus, sys))
    re_ts = Float64.(hydro_ts[!, Symbol(hy.Name)])
    op_cost = HydroGenerationCost(;
        variable=FuelCurve(; value_curve=LinearCurve(3.0), fuel_cost=1.0), fixed=0.0)
    _add_hydro(sys, bus;
        name=hy.Name, pmin=0.0, pmax=hy.Pmax, ramp_rate=hy.Pmax,
        cost=op_cost, pm=PrimeMovers.HY, ts=re_ts)
end
println("  Added $(nrow(df_hydro_large)) large hydro generators")

# Nuclear
println("Building nuclear generators...")
for th in eachrow(df_nuclear)
    bus = first(get_components(x -> PSY.get_number(x) == th.bus_id, Bus, sys))
    op_cost = ThermalGenerationCost(;
        variable=FuelCurve(; value_curve=LinearCurve(1.1), fuel_cost=1.0),
        fixed=0.0, start_up=0.0, shut_down=0.0)
    _add_nuclear(sys, bus, name=th.Name, fuel=ThermalFuels.NUCLEAR, cost=op_cost,
                 pmin=th.Pmin, 
                 pmax=th.Pmax, ramp_rate=th.maxRamp10/10.0, pm=PrimeMovers.ST)
end
println("  Added $(nrow(df_nuclear)) nuclear generators")


# Hydrogen generators — Zone J (bus 81: 5249.58368961999 MW) and Zone K (bus 80: 2579.9 MW)
# From GenX capacity.csv: NY_Z_J/K_hydrogen_hframe_cc_retrofitngcc_moderate_0
# Heat rate: 6.38 MMBtu/MWh (CC), fuel price: $29.26/MMBtu (constant, from GenX Fuels_data.csv)
# Variable cost ≈ $187/MWh — dispatches only when nothing else can serve load
println("Building hydrogen generators...")
#hydrogen_gens = [
#    (bus_id=81, name="Hydrogen_ZoneJ", pmax=5249.58368961999,  pmin=5249.58368961999  * 0.2),
#    (bus_id=80, name="Hydrogen_ZoneK", pmax=2579.9,  pmin=2579.9  * 0.2),
#]
# Parameters from NY_Z_J/K_hydrogen_hframe_cc_retrofitngcc_moderate_0 in GenX Thermal.csv
#hydrogen_heat_rate  = 6.08  # MMBtu/MWh
#hydrogen_fuel_price = 29.26 # $/MMBtu (fixed, from GenX Fuels_data.csv)

for hg in eachrow(df_hydrogen)
    bus = first(get_components(x -> PSY.get_number(x) == hg.bus_id, Bus, sys))
    # Ramp: 0.64%/min × 60 min/h = 38.4% of Pmax per hour
    ramp_rate = hg.pmax * 0.1
    hydrogen_fuel_cost_ts = fill(hg.hydrogen_fuel_price, 8760)
    _add_thermal(sys, bus,
        name=hg.name,
        fuel=ThermalFuels.OTHER,
        heat_rate=LinearCurve(hg.hydrogen_heat_rate),
        fuel_cost_ts=hydrogen_fuel_cost_ts,
        pmin=hg.pmin,
        pmax=hg.pmax,
        ramp_rate=ramp_rate,
        pm=PrimeMovers.CC,
    )
    #println("  Added $(hg.name): $(hg.pmax) MW, pmin=$(round(hg.pmin; digits=1)) MW, ramp=$(round(ramp_rate; digits=1)) MW/h @ \$$(round(hg.hydrogen_heat_rate * hydrogen_fuel_price; digits=1))/MWh")
end

# Storage (capacity is static; no time series)
println("Building storage...")
for sto in eachrow(df_storage)
    bus = first(get_components(x -> PSY.get_number(x) == sto.bus_id, Bus, sys))
    op_cost = StorageCost(charge_variable_cost=CostCurve(LinearCurve(0.0)))
    _add_storage(sys, bus, sto.Name, sto.EndCap, sto.EndEnergyCap, 0.92, op_cost)
end
println("  Added $(nrow(df_storage)) li-ion storage devices")

# Pumped hydro storage — Zone A (bus 54: 240 MW / 3720 MWh) and Zone F (bus 40: 1166.7 MW / 18083.8 MWh)
# Efficiency 0.866 each way (round-trip ~75%) matching GenX Storage.csv
println("Building pumped hydro storage...")
#pumped_hydro = [
#    (bus_id=54, name="PumpedHydro_ZoneA", power_mw=240.0,  energy_mwh=3720.0),
#    (bus_id=40, name="PumpedHydro_ZoneF", power_mw=1166.7, energy_mwh=18083.8),
#]
for ph in eachrow(df_pump)
    bus = first(get_components(x -> PSY.get_number(x) == ph.bus_id, Bus, sys))
    op_cost = StorageCost(charge_variable_cost=CostCurve(LinearCurve(0.0)))
    _add_storage(sys, bus, ph.name, ph.power_mw, ph.energy_mwh, 0.866, op_cost)
    println("  Added $(ph.name): $(ph.power_mw) MW / $(ph.energy_mwh) MWh")
end



println("Static grid complete.")
println("  Buses:          $(length(collect(get_components(Bus, sys))))")
println("  Lines:          $(length(collect(get_components(Line, sys))))")
println("  Transformers:   $(length(collect(get_components(Transformer2W, sys))))")
println("  ThermalStandard:$(length(collect(get_components(ThermalStandard, sys))))")
println("  Storage:        $(length(collect(get_components(EnergyReservoirStorage, sys))))")

###############################################################################
# Attach time series for sim_year and serialize
###############################################################################

# --- Wind ---
wind_ts_file = joinpath(ENV["TIMESERIES_DIR"], "wind_$(sim_year).csv")
wind_ts = CSV.read(wind_ts_file, DataFrame)
for gen in eachrow(df_wind)
    bus = first(get_components(x -> PSY.get_number(x) == gen.bus_id, Bus, sys))
    re_ts = Float64.(wind_ts[!, Symbol(gen.Name)])
    op_cost = RenewableGenerationCost(; variable=CostCurve(; value_curve=LinearCurve(1.0)))
    _add_wind(sys, bus, gen.Name, gen.Pmax, op_cost, re_ts)
end
println("  Added $(nrow(df_wind)) wind generators")


# --- Solar UPV ---
upv_ts_file = joinpath(ENV["TIMESERIES_DIR"], "solar_$(sim_year).csv")
upv_ts = CSV.read(upv_ts_file, DataFrame)
for gen in eachrow(df_solar_upv)
    bus = first(get_components(x -> PSY.get_number(x) == gen.bus_id, Bus, sys))
    re_ts = Float64.(upv_ts[!, Symbol(gen.Name)])
    op_cost = RenewableGenerationCost(; variable=CostCurve(; value_curve=LinearCurve(1.0)))
    _add_upv(sys, bus, gen.Name, gen.Pmax, op_cost, re_ts)
end
println("  Added $(nrow(df_solar_upv)) solar UPV generators")

# --- Load (per-component bus buildup + zone-level DPV/small-hydro subtraction) ---
println("Building composite load...")
scaling = config["load_scaling"]
components = [("base", "baseline"), ("res", "resstock"),
              ("com", "comstock"), ("ev", "ev")]

# 1. Build bus_load using each component's own participation_factor
bus_load = Dict{Int, Vector{Float64}}()
bus_zone = Dict{Int, String}()
for (key, name) in components
    cfg = CSV.read(joinpath(ENV["RUN_DIR"], "config", "load", "load_$(name)_config.csv"), DataFrame)
    ts  = CSV.read(joinpath(ENV["TIMESERIES_DIR"], "load_$(name)_$(sim_year).csv"), DataFrame)
    "load_MW" in names(cfg) && DataFrames.rename!(cfg, :load_MW => :bus_load_MW)
    s = scaling[key]
    for r in eachrow(cfg)
        b = Int(r.bus_id)
        bus_zone[b] = r.zone
        contrib = s * r.participation_factor .* Float64.(ts[!, Symbol(r.zone)])
        bus_load[b] = get(bus_load, b, zeros(8760)) .+ contrib
    end
end

# 2. Gross zone totals (for proportional offset distribution)
zone_totals = Dict{String, Vector{Float64}}()
for (b, ts) in bus_load
    z = bus_zone[b]
    zone_totals[z] = get(zone_totals, z, zeros(8760)) .+ ts
end

# 3. Zone-level DPV + small hydro offsets (normalized ts × Pmax, summed by zone)
dpv_ts = CSV.read(joinpath(ENV["TIMESERIES_DIR"], "solar_$(sim_year).csv"), DataFrame)
offset_z = Dict{String, Vector{Float64}}()
for d in eachrow(df_solar_dpv)
    offset_z[d.zone] = get(offset_z, d.zone, zeros(8760)) .+
                       d.Pmax .* Float64.(dpv_ts[!, Symbol(d.Name)])
end
for hy in eachrow(filter(row -> row.is_small, df_hydro))
    offset_z[hy.zone] = get(offset_z, hy.zone, zeros(8760)) .+
                       hy.Pmax .* Float64.(hydro_ts[!, Symbol(hy.Name)])
end

# 4. Subtract offsets from each bus, weighted by its share of gross zone load
for (b, ts) in bus_load
    z = bus_zone[b]
    haskey(offset_z, z) || continue
    share = ts ./ max.(zone_totals[z], 1e-9)
    ts .-= share .* offset_z[z]
end

# 5. Add to system (clamp ≥ 0)
for (b, ts) in bus_load
    bus = first(get_components(x -> PSY.get_number(x) == b, Bus, sys))
    _build_load(sys, bus, "load_$(b)", max.(ts, 0.0))
end
println("  Added $(length(bus_load)) loads")

# --- Reserves ---
println("Adding reserves...")
add_reserves(sys)
println("  Reserves added")

#
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
##
#

#
#
#
#
#
#
#

###############################################################################
# Simulation setup
###############################################################################
year_output_dir = joinpath(output_dir, string(sim_year))
mkpath(year_output_dir)

solver = optimizer_with_attributes(
    Gurobi.Optimizer,
    "TimeLimit"   => 10000.0,
    "OutputFlag"  => 1,
    "LogToConsole" => 0,
    #"DualReductions"  => 0,   # ← disambiguates infeas vs unbounded
    #"LogFile"     => joinpath(year_output_dir, "gurobi.log"),
    "MIPGap"      => 1e-2,
)


PSY.transform_single_time_series!(sys, Hour(horizon), Hour(interval))

template_uc = PSI.template_unit_commitment(;
    network=NetworkModel(PSI.PTDFPowerModel, use_slacks=true, PTDF_matrix=PTDF(sys)),
)

set_device_model!(template_uc, ThermalStandard, ThermalBasicDispatch)
set_device_model!(template_uc, PSY.Source, ImportExportSourceModel)
set_device_model!(template_uc, StandardLoad, StaticPowerLoad)
set_device_model!(template_uc, EnergyReservoirStorage, StorageDispatchWithReserves)
set_device_model!(template_uc, Transformer2W, StaticBranch)
set_device_model!(template_uc, Line, StaticBranch)
#set_device_model!(template_uc, TwoTerminalGenericHVDCLine, HVDCTwoTerminalLossless)
set_device_model!(template_uc, RenewableDispatch, RenewableFullDispatch)
set_device_model!(template_uc, HydroDispatch, HydroDispatchRunOfRiver)
set_service_model!(template_uc,
    ServiceModel(TransmissionInterface, ConstantMaxInterfaceFlow; use_slacks=true))
set_service_model!(template_uc,
    ServiceModel(VariableReserve{ReserveUp}, RangeReserve; use_slacks=true))

models = SimulationModels(
    decision_models=[
        DecisionModel(
            template_uc,
            sys,
            name="UC",
            optimizer=solver,
            initialize_model=false,
            optimizer_solve_log_print=true,
            check_numerical_bounds=false,
            warm_start=true,
            system_to_file=false,
            store_variable_names=false
        ),
    ],
)

sequence = SimulationSequence(models=models, ini_cond_chronology=InterProblemChronology())

steps = floor(Int, (8760 - horizon) / interval) + 1

sim = Simulation(
    name="$(run_name)_$(sim_year)",
    steps=steps,
    models=models,
    sequence=sequence,
    simulation_folder=year_output_dir,
)

###############################################################################
# Build and execute
###############################################################################
println("Building simulation for year $(sim_year) ($(steps) steps, $(horizon)h horizon)...")
build!(sim, serialize=true)
uc_model = first(PSI.get_decision_models(models))
serialize_optimization_model(uc_model)
println("JuMP model serialized to $(PSI.get_output_dir(uc_model))")
println("Executing simulation...")
execute!(sim, enable_progress_bar=true)


###############################################################################
# Extract and save results
###############################################################################
results     = SimulationResults(sim; ignore_status=true)
results_uc  = get_decision_problem_results(results, "UC")
set_system!(results_uc, sys)
variables   = PSI.read_realized_variables(results_uc)

results_path = joinpath(results.path, "results")
mkpath(results_path)

export_results_csv(results_uc, variables, "UC", results_path)
println("Results saved to $(results_path)")

optimizer_stats = PSI.read_optimizer_stats(results_uc)
CSV.write(joinpath(results_path, "optimizer_stats.csv"), optimizer_stats)
total_objective = sum(optimizer_stats.objective_value)
println("Total simulation objective value: $(round(total_objective; digits=2))")

println("\nSimulation complete!")
println("  Year:         $(sim_year)")
println("  Steps:        $(steps)")
println("  Results path: $(results_path)")
for (name, df) in variables
    println("  $(name): $(nrow(df)) rows x $(ncol(df)-1) components")
end


# --- Cleanup: drop the big artifacts once CSVs are written ---
store_dir = joinpath(results.path, "data_store")
isdir(store_dir) && rm(store_dir; recursive=true)

problems_dir = joinpath(results.path, "problems")
isdir(problems_dir) && rm(problems_dir; recursive=true)


exit(0)
