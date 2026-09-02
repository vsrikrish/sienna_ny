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
    - interconnect_prices: cost to import energy from neighbour ISOs
    - load_shed_penalty: cost applyied to load shedding
    - fuel_price_file: a file with fuel prices. Default: `time_series/fuelPriceWeekly_2023.csv`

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





