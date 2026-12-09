# Overview

This repository uses sienna for power grid simulations of the New York State electrical grid. It's built on [nygrid2sienna](https://github.com/NatLabRockies/nygrid2sienna) and the example from [Building a System from CSV Files](https://nrel-sienna.github.io/PowerSystems.jl/stable/how_to/build_system_with_files/). 

# Repository structure

- src 
- time series
- runs
    - run_name
        simulation.json
        - config
            - gen
            - grid
            - load
        - output



#### Time series data

- time_series/{climate_scenario}

Climate scenario is one of:
    - historical
    - rcp45cooler
    - rcp45hotter
    - rcp85cooler
    - rcp85hotter

## Installation

If you have a gurobi license, save your `gurobi.lic` in your home directory before the installation.

- Open `julia` in the project directory
- Enter package mode `[` 
- Activate the project and install the packages from `Project.toml`
```julia
]
activate .
instantiate
```
> [!NOTE]  
> You can also install python (for post-processing) using `uv sync` (packages are defined in `pyproject.toml`).

The scripts that build a run's inputs from a GenX solution (every generator and storage file, stand-in wind and
solar series, and GenX tie limits) are in the `genx-downscale` submodule
([vsrikrish/genx-downscale](https://github.com/vsrikrish/genx-downscale)). Clone with `git clone
--recurse-submodules`, or run `git submodule update --init` in an existing clone; `uv sync` then installs it as the
`genx_downscale` package. `runs/genx_lc` was built this way from GenX's least-cost solution (inputs_p3 base study).

# How to run

Run the simulation from the project root folder.

`./run_simulation.sh`

The model can also run in parallel, for that invoke `run_simulation_parallel.sh` and input the number of jobs to run in parallel. The parallelization is achieved by running one year per job. If you want to run 4 years in parallel just run:

`./run_simulation_parallel.sh "" 4`

# Running on Windows

```powershell
powershell

Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
powercfg /setactive SCHEME_MIN   # High performance
.\run_simulation.ps1

```

I had to add the package `MbedTLS_jll`

```julia
]
activate .
add MbedTLS_jll
```

Or

```
julia --project=.
]
add MbedTLS_jll
```

Parallel on windows
```
cd C:\Users\ls2236\Projects\sienna_ny
powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\run_simulation_parallel.ps1
```
# Enviroment set up

`config.env` defines the directories used by `./run_simulation.sh`.

- RUN_NAME: the run folder name for `runs/<RUN_NAME>`
- CLIMATE_SCENARIO: time series name for `time_series/<CLIMATE_SCENARIO>`

> [!NOTE]  
> `./run_simulation.sh` calls `src/FULL_SIMULATION.jl` that runs the simulation.


# Run set up

A test run is available at `runs/test_run`. You can create as many runs as you like, I suggest copying the test_run folder and modifying it according to your needs. A brief description of each run component:

- config
    - gen
    - grid
    - load
- simulation.json: parameters used by the main script `src/FULL_SIMULATION.jl` 
    - sim_years: years to simulate
    - horizon: how many hours ahead should the model use to optimize the solution
    - interval: optimization period 
    - base_power: it's a sienna parameter that scales generators base power (it's usally `100`)
    - load_scaling: coefficients to multiply the load time series files located at `time_series/<CLIMATE_SCENARIO>`. The files are `load_baseline_<YEAR>.csv` `load_resstock_<YEAR>.csv` `load_comstock_<YEAR>.csv` `load_ev_<YEAR>.csv`
    - interconnect_prices: cost to import energy from neighbour ISOs, in $/MWh, one price per neighboring system (the
      `interface` column of `config/grid/external_interconnects.csv`: PJM, NEISO, IESO, HQ), the same in every hour.
      Raise or lower them to test how much the results depend on imports. In `test_run` they are 50 $/MWh, below the
      hydrogen units' marginal cost (about 178 $/MWh), so the model uses imports, up to the Source caps and
      transmission limits, before the hydrogen units. The run prints the import prices and the hydrogen units'
      marginal costs at startup
    - load_shed_penalty: cost applyied to load shedding
    - fuel_price_file: a file with fuel prices. Default: `time_series/fuelPriceWeekly_2023.csv`
    - Optional keys (with a key missing, the model is upstream sienna_ny's; details in `src/network_options.jl`):
        - transmission_ratings: `"static"` or `"dynamic"`. Dynamic scales the limits of the internal interfaces and
          the ratings of the lines that have their own rating (three border lines) by hourly ratios in
          `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv` (in `time_series/<CLIMATE_SCENARIO>`, from
          `preprocessing/make_ratings.py`)
        - tie_limits: `"static"` or `"hourly"`. `"hourly"` sets hourly import and export caps per Source from
          `tie_limits_<YEAR>.csv` (MW columns `<Source>_import` and `<Source>_export`)
        - export_price: what an export earns, $/MWh (default 0.01, so the model exports only output it cannot use in
          NY). The run warns if it is above the cheapest import price, because the model could then import power and
          export it again for a profit, to the same neighbor or another, up to the Source caps and transmission limits
        - internal_interface_slack: `false` makes IF_1 to IF_11 hard limits; the import corridors keep their slack
        - interface_penalty: cost of interface slack in $/MWh. Without it, `load_shed_penalty` is applied to a
          per-unit slack, so an overload costs `load_shed_penalty / base_power` $/MWh (50 $/MWh in `test_run`)
        - zonal_shedding: `true` adds a `Shed_<bus>` unit at every load bus at `load_shed_penalty` $/MWh, so load
          can go unserved inside a zone whose imports a binding interface limits. The Shed_ units appear among the
          ThermalStandard results
        - thermal_formulation: `"basic_dispatch"` (default; every thermal unit runs at or above Pmin),
          `"dispatch_no_min"` (continuous, 0 to Pmax) or `"basic_uc"` (on/off binaries). Use one of the last two with
          a gas fleet from `genx_downscale` (`build` or `gas`)
        - source_reservation: `false` drops the binary that stops a Source importing and exporting in the same hour
        - solver (`"gurobi"` or `"highs"`), mip_gap, time_limit, threads
        - start_step, max_steps: simulate a window of the year (steps of `interval` hours)
        - price_duals: `true` records balance, branch and interface duals and writes `ptdf.csv` and
          `interface_branches.csv`; `scripts/nodal_prices.py` turns them into hourly nodal and zonal prices

Besides PowerSimulations' variable files and `optimizer_stats.csv`, each year's results folder holds `branches.csv`,
`branch_flows.csv`, `zone_flows.csv`, `ties.csv`, `interfaces.csv`, `unserved_by_zone.csv`, `unserved_by_bus.csv`,
`unserved_summary.csv`, `co2_by_unit.csv`, `co2_hourly_by_zone.csv`, `curtailment_by_unit.csv`,
`curtailment_hourly.csv`, `curtailment_summary.csv` and `timing.json`, and `shed_units.csv` when `zonal_shedding` is
true. `scripts/plot_zone_flows.py` draws a week of zone-to-zone flows. For comparing results folders,
`scripts/compare_runs.py` gives yearly totals side by side, `scripts/shed_compare.py` lists shedding events by zone
and the interfaces at a limit during shedding, and `scripts/pockets.py` finds the groups of zones that binding limits
(interfaces and branch ratings) cut off from each other. `scripts/load_vs_genx.py` compares a run's load with a GenX
case's demand by GenX zone. `batch/` runs sets of jobs on Hopper (the lab's SLURM cluster), Spiedie (Binghamton) and
AWS Batch (see `batch/README.md`); `scripts/hopper/` holds the one-off Hopper scripts for line ratings and timing.

Curtailment is available energy that the model did not use. For wind, utility-scale solar and large hydro, available
energy is the hourly capacity factor times Pmax, and curtailment is that minus dispatch. Distributed solar and small
hydro are not dispatched: `FULL_SIMULATION.jl` subtracts them from the bus loads before the optimization. In hours
when they exceed a zone's gross load, the zone's bus loads are set to 0 and the excess is lost. That loss appears
with type `behind_meter` in `curtailment_hourly.csv` and `curtailment_summary.csv`.

> [!WARNING]  
> All time series are normalized before going into the model. For example, if the model is running for the year 2000, it will first normalize all time series to 2019. Thus, it's always 2019 for the model regardless of what year is originally in the input files (This applies for all files in `time_series`).

**On the config and time series files:**

A high-level description of how the repository works:

*Grid and topology*

Most of these files should not change, other than some connections expansions.

*time series*

Renewables (solar, wind and hydro) and load time series. Load has 4 components: baseline, resstock, comstock and ev. Loads are by zone, and renewables by generator. There's no leap day, all files have exactly 8760 rows.

To recover the renewables full generation, multiply the Pmax from each resource config file located in the run folder runs/{run_name}/config/gen. The idea is to recycle the same time series, by just changing the Pmax, as the variability is weather-dependent

*climate scenarios*

Time series are weather-dependent, what makes them different is the climate scenario (historical, rcp45cooler, etc)





# Notes

- External zones are not modeled (there's no information about their supply/demand capabilities). They work like a generator with no ramp or Pmin constraints. Exports should be modeled as a last resort to absorb excess supply (overgeneration), and not as profit. Removing exports was not a good idea because some generators (like nuclear, hydrogen, hydro) have a Pmin constraint, if the demand is lower than all those generators operating at Pmin, the solution becomes unfeasible. Basically, the simulation needs the flexibility from exports. 

# Issues

- Results path is way too long, example for the year 1982: `runs/nyserda_clean_historical/output/1982/nyserda_clean_historical_1982/results`





