"""Temperature derating of thermal plants: design only, not implemented.

Goal: an hourly `max_active_power` ratio per ThermalStandard (0-1), from the same weather sources as the line ratings
(preprocessing.weather), so that hot hours lower available thermal capacity.

Inputs
  - plant-site hourly air temperature from a WeatherSource (nearest cell to each plant's bus), and near-surface
    humidity if the product has it, for wet-bulb temperature (check TGW's hourly variable list on Hopper);
  - plant technology from thermal_config.csv (UnitType) and the hydrogen units (combined cycle);
  - cooling type per plant (once-through, recirculating, air-cooled), which the configs do not have yet: EIA-860
    schedule 6.2 lists it by plant.

Capacity vs temperature, by technology (coefficients to be chosen and cited before use)
  - combustion turbines and the gas-turbine part of combined cycles, including the hydrogen units: output falls
    roughly linearly above ISO conditions (15 deg C) as air density drops; use published manufacturer curves;
  - steam turbines and nuclear: limited by the cooling water. There are no water-temperature simulations, so derive
    intake temperature from air temperature with the logistic regression of Mohseni et al. (1998, Water Resources
    Research 34(10), 2685-2692), fitted to USGS gauges near the intakes (Hudson River, Lake Ontario, Long Island
    Sound); recirculating plants use wet-bulb temperature instead; once-through plants also face thermal-discharge
    limits in permits;
  - check the result against NYISO Gold Book summer and winter capability for each unit.

In the model
  - add a SingleTimeSeries "max_active_power" (the ratio) to each ThermalStandard and enable it with
    DeviceModel(ThermalStandard, ThermalBasicDispatch;
                time_series_names = Dict(ActivePowerTimeSeriesParameter => "max_active_power"));
    PowerSimulations 0.33.5 checks for it in thermalgeneration_constructor.jl (lines 82 and 183). Confirm that
    ThermalBasicDispatch applies it as an upper bound before relying on it.
"""


def thermal_ratios(plants, weather, technology_curves):
    """Hourly capacity ratio per plant (8760 x plants). Not implemented: see the module docstring."""
    raise NotImplementedError("thermal derating is a design note; see preprocessing/thermal_derate.py")
