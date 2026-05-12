using PowerSystems
const PSY = PowerSystems



const TIMESTAMPS_2019 = DateTime("2019-01-01T00:00:00"):Hour(1):DateTime("2019-12-31T23:00:00")



"""
    subtract_from_load!(bus_load, gen_ts, gen_config)

Subtract generator output from bus-level load in place.
- bus_load: Dict{Int, Vector{Float64}}, keys are bus_ids, values are 8760 MW vectors.
- gen_ts: DataFrame with `datetime` + one column per gen Name (normalized [0,1]).
- gen_config: DataFrame with `Name`, `bus_id`, `Pmax`.
"""
function subtract_from_load!(bus_load, gen_ts, gen_config)
    for g in eachrow(gen_config)
        bus = Int(g.bus_id)
        haskey(bus_load, bus) || continue
        bus_load[bus] .-= g.Pmax .* Float64.(gen_ts[!, Symbol(g.Name)])
    end
    return bus_load
end




###############################################################################
# Grid builder functions (from nygrid2sienna/clcpa2040)
###############################################################################

function _build_bus(sys, number, name, bustype, angle, magnitude, voltage_limits, base_voltage, area; available=true)
    bus = PSY.ACBus(
        number=number,
        name=name,
        bustype=bustype,
        angle=angle,
        magnitude=magnitude,
        voltage_limits=voltage_limits,
        base_voltage=base_voltage,
        area=area,
        available=available,
    )
    add_component!(sys, bus)
end

function _build_lines(sys; frombus::PSY.Bus, tobus::PSY.Bus, name, r, x, b, rating)
    device = PSY.Line(
        name=name,
        available=true,
        active_power_flow=rating / 100.0,
        reactive_power_flow=0.0,
        arc=PSY.Arc(from=frombus, to=tobus),
        r=r,
        x=x,
        b=(from=b, to=b),
        rating=rating / 100.0,
        angle_limits=PSY.MinMax((-1.571 * 2, 1.571 * 2)),
    )
    PSY.add_component!(sys, device)
    return device
end


function _build_transformers(sys; frombus::PSY.Bus, tobus::PSY.Bus, name, r, x, b, rating)
    device = PSY.Transformer2W(
        name=name,
        available=true,
        active_power_flow=rating / 100.0,
        reactive_power_flow=0.0,
        arc=PSY.Arc(from=frombus, to=tobus),
        r=r,
        x=x,
        primary_shunt=b,
        rating=rating / 100.0,
        base_power=100.0,
    )
    PSY.add_component!(sys, device)
    return device
end


function _build_hvdc(sys; frombus::PSY.Bus, tobus::PSY.Bus, name, r, x, b, rating)
    device = PSY.TwoTerminalHVDCLine(
        name=name,
        available=true,
        active_power_flow=rating / base_power,
        arc=PSY.Arc(from=frombus, to=tobus),
        active_power_limits_from=PSY.MinMax((-rating / base_power, rating / base_power)),
        active_power_limits_to=PSY.MinMax((-rating / base_power, rating / base_power)),
        reactive_power_limits_from=PSY.MinMax((-rating / base_power, rating / base_power)),
        reactive_power_limits_to=PSY.MinMax((-rating / base_power, rating / base_power)),
        loss=LinearCurve(0.0),
    )
    PSY.add_component!(sys, device)
    return device
end


function _build_interface_flow(sys; name, rating_lb, rating_ub, ifdict)
    service = PSY.TransmissionInterface(
        name=name,
        available=true,
        active_power_flow_limits=PSY.MinMax((rating_lb / 100.0, rating_ub / 100.0)),
        violation_penalty=0.0,
        direction_mapping=ifdict
    )
    contri_devices = PSY.get_components(
        x -> haskey(ifdict, PSY.get_name(x)),
        ACBranch,
        sys,
    )
    PSY.add_service!(sys, service, contri_devices)
    return service
end


###############################################################################
# Generator builder functions
###############################################################################

function _add_thermal(
    sys,
    bus::PSY.Bus;
    name,
    fuel::PSY.ThermalFuels,
    pmin,
    pmax,
    ramp_rate,
    heat_rate::PSY.LinearCurve,
    fuel_cost_ts::Vector,
    pm::PSY.PrimeMovers,
)
    # Create device with placeholder fuel_cost=1.0
    device = PSY.ThermalStandard(
        name=name,
        available=true,
        status=true,
        bus=bus,
        active_power=0.0,
        reactive_power=0.0,
        rating=pmax / base_power,
        active_power_limits=PSY.MinMax((pmin / base_power, pmax / base_power)),
        reactive_power_limits=nothing,
        ramp_limits=(up=ramp_rate / base_power, down=ramp_rate / base_power),
        operation_cost=ThermalGenerationCost(
            variable=FuelCurve(; value_curve=heat_rate, fuel_cost=1.0),
            fixed=0.0,
            start_up=0.0,
            shut_down=0.0),
        base_power=base_power,
        time_limits=(up=1.0, down=1.0),
        prime_mover_type=pm,
        fuel=fuel,
        time_at_status=999.0,
        ext=Dict{String,Any}(),
    )
    PSY.add_component!(sys, device)

    # Attach hourly fuel cost time series
    PSY.add_time_series!(
        sys,
        device,
        PSY.SingleTimeSeries(
            "fuel_cost",
            TimeArray(TIMESTAMPS_2019, fuel_cost_ts),
            scaling_factor_multiplier=nothing,
        )
    )

    # Update operation cost to reference the time series key
    fuel_curve = FuelCurve(; value_curve=heat_rate, fuel_cost=get_time_series_keys(device)[1])
    set_operation_cost!(device, ThermalGenerationCost(;
        variable=fuel_curve,
        fixed=0.0,
        start_up=0.0,
        shut_down=0.0,
    ))
    return device
end

function _add_fuel_cost(heatrate1, heatrate0, zone, fuel, pmin, priceTable)
    heat_rate_curve = LinearCurve(heatrate1, heatrate0)
    if fuel == "Coal"
        fuelPrice = priceTable[!, "coal_NY"]
    elseif fuel == "Natural Gas"
        fuelPrice = priceTable[!, "NG_A2E"]
        if zone in ["F", "G", "H", "I"]
            fuelPrice = priceTable[!, "NG_F2I"]
        end
        if zone == "K"
            fuelPrice = priceTable[!, "NG_J"]
        end
        if zone == "J"
            fuelPrice = priceTable[!, "NG_K"]
        end
    elseif fuel == "Fuel Oil 2" || fuel == "Kerosene"
        if zone in ["F", "G", "H", "I"]
            fuelPrice = priceTable[!, "FO2_DSNY"]
        else
            fuelPrice = priceTable[!, "FO2_UPNY"]
        end
    elseif fuel == "Fuel Oil 6"
        if zone in ["F", "G", "H", "I"]
            fuelPrice = priceTable[!, "FO6_DSNY"]
        else
            fuelPrice = priceTable[!, "FO6_UPNY"]
        end
    else
        error("Error: Undefined fuel type!")
    end
    return heat_rate_curve, fuelPrice
end

function _add_nuclear(
    sys,
    bus::PSY.Bus;
    name,
    fuel::PSY.ThermalFuels,
    pmin,
    pmax,
    ramp_rate,
    cost::PSY.OperationalCost,
    pm::PSY.PrimeMovers,
)
    device = PSY.ThermalStandard(
        name=name,
        available=true,
        status=true,
        bus=bus,
        active_power=0.0,
        reactive_power=0.0,
        rating=pmax / base_power,
        active_power_limits=PSY.MinMax((pmin / base_power, pmax / base_power)),
        reactive_power_limits=nothing,
        ramp_limits=(up=ramp_rate / base_power, down=ramp_rate / base_power),
        operation_cost=cost,
        base_power=base_power,
        time_limits=(up=1.0, down=1.0),
        prime_mover_type=pm,
        fuel=fuel,
        time_at_status=999.0,
        ext=Dict{String,Any}(),
    )
    PSY.add_component!(sys, device)
    return device
end

function _add_hydro(
    sys,
    bus::PSY.Bus;
    name,
    pmin,
    pmax,
    ramp_rate,
    cost::PSY.OperationalCost,
    pm::PSY.PrimeMovers,
    ts,
)
    device = PSY.HydroDispatch(
        name=name,
        available=true,
        bus=bus,
        active_power=pmax / base_power,
        reactive_power=0.0,
        rating=pmax / base_power,
        prime_mover_type=pm,
        active_power_limits=PSY.MinMax((pmin / base_power, pmax / base_power)),
        reactive_power_limits=nothing,
        ramp_limits=(up=ramp_rate / base_power, down=ramp_rate / base_power),
        time_limits=(up=1.0, down=1.0),
        base_power=base_power,
        operation_cost=cost,)

    PSY.add_component!(sys, device)
    PSY.add_time_series!(
        sys,
        device,
        PSY.SingleTimeSeries(
            "max_active_power",
            TimeArray(TIMESTAMPS_2019, ts),
            scaling_factor_multiplier=PSY.get_max_active_power,
        )
    )
    return device
end

function _add_wind(sys, bus::PSY.Bus, name, rating, op_cost, re_ts)
    wind = PSY.RenewableDispatch(
        name=name,
        available=true,
        bus=bus,
        active_power=rating / 100.0,
        reactive_power=0.0,
        rating=rating / 100.0,
        prime_mover_type=PSY.PrimeMovers.WT,
        reactive_power_limits=(min=0.0, max=1.0 * rating / 100.0),
        power_factor=1.0,
        operation_cost=op_cost,
        base_power=100,
    )
    add_component!(sys, wind)

    PSY.add_time_series!(
        sys,
        wind,
        PSY.SingleTimeSeries(
            "max_active_power",
            TimeArray(TIMESTAMPS_2019, re_ts),
            scaling_factor_multiplier=PSY.get_max_active_power,
        )
    )
    return wind
end

function _add_upv(sys, bus::PSY.Bus, name, rating, op_cost, re_ts)
    solar = PSY.RenewableDispatch(
        name=name,
        available=true,
        bus=bus,
        active_power=rating / 100.0,
        reactive_power=0.0,
        rating=rating / 100.0,
        prime_mover_type=PSY.PrimeMovers.PVe,
        reactive_power_limits=(min=0.0, max=1.0 * rating / 100.0),
        power_factor=1.0,
        operation_cost=op_cost,
        base_power=100,
    )
    add_component!(sys, solar)

    PSY.add_time_series!(
        sys,
        solar,
        PSY.SingleTimeSeries(
            "max_active_power",
            TimeArray(TIMESTAMPS_2019, re_ts),
            scaling_factor_multiplier=PSY.get_max_active_power,
        )
    )

    return solar
end

function _add_storage(sys, bus::PSY.Bus, name, power_capacity, energy_capacity, efficiency, op_cost)
    device = PSY.EnergyReservoirStorage(
        name=name,
        available=true,
        bus=bus,
        prime_mover_type=PSY.PrimeMovers.BA,
        storage_technology_type=StorageTech.LIB,
        storage_capacity=energy_capacity / 100.0,
        storage_level_limits=(min=0.1, max=1.0),
        initial_storage_capacity_level=0.5,
        rating=power_capacity / 100.0,
        active_power=power_capacity / 100.0,
        input_active_power_limits=(min=0.0, max=power_capacity / 100.0),
        output_active_power_limits=(min=0.0, max=power_capacity / 100.0),
        efficiency=(in=efficiency, out=efficiency),
        reactive_power=0.0,
        reactive_power_limits=nothing,
        base_power=100.0,
        operation_cost=op_cost
    )
    PSY.add_component!(sys, device)
    return device
end

function _build_load(sys, bus::PSY.Bus, name, load_ts)
    if maximum(load_ts) == 0.0
        maxload = minimum(load_ts) / base_power
    else
        maxload = maximum(load_ts) / base_power
    end
    load = PSY.StandardLoad(
        name=name,
        available=true,
        bus=bus,
        base_power=100.0,
        max_constant_active_power=maxload,
    )
    add_component!(sys, load)

    if maximum(load_ts) == 0.0 && minimum(load_ts) == 0.0
        PSY.add_time_series!(
            sys,
            load,
            PSY.SingleTimeSeries(
                "max_active_power",
                TimeArray(TIMESTAMPS_2019, load_ts),
                scaling_factor_multiplier=PSY.get_max_active_power,
            )
        )
    elseif maximum(load_ts) == 0.0
        PSY.add_time_series!(
            sys,
            load,
            PSY.SingleTimeSeries(
                "max_active_power",
                TimeArray(TIMESTAMPS_2019, load_ts / minimum(load_ts)),
                scaling_factor_multiplier=PSY.get_max_active_power,
            )
        )
    else
        PSY.add_time_series!(
            sys,
            load,
            PSY.SingleTimeSeries(
                "max_active_power",
                TimeArray(TIMESTAMPS_2019, load_ts / maximum(load_ts)),
                scaling_factor_multiplier=PSY.get_max_active_power,
            )
        )
    end

    return load
end
