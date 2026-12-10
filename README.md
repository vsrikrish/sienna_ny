# sienna_ny

**ACORN (A Climate-informed Operational Reliability Network)**

sienna_ny is the Sienna implementation of ACORN, an hourly production-cost model of the New York State grid, written
in Julia with PowerSimulations.jl 0.33.5. It is a fork of [britols/sienna_ny](https://github.com/britols/sienna_ny)
that adds model options set in `simulation.json`, weather-dependent transmission ratings (`preprocessing/`), the output
files listed under Outputs, scripts for batch runs (`batch/`) and for analysis (`scripts/`), and the load model as a
git submodule (`ny-load-model/`).

## Purpose

sienna_ny simulates the grid one weather year at a time. It is built on
[nygrid2sienna](https://github.com/NatLabRockies/nygrid2sienna) and the PowerSystems.jl example [Build a System using
.csv files](https://sienna-platform.github.io/PowerSystems.jl/v5.5.0/how_to/build_system_with_files/). For each year,
`src/FULL_SIMULATION.jl` builds the system from a run's configuration files and the year's time series. It then solves
a sequence of optimization problems that minimize operating cost, each looking `horizon` hours ahead and each starting
`interval` hours after the one before (both set in `simulation.json`).

- Network: the reduced NYgrid network from nygrid2sienna, with a DC power flow (PTDF). Lines inside New York have no
  rating of their own; flows inside the state are limited by the 11 NYISO interfaces (`IF_1` to `IF_11`). The border
  branches to each neighbor except HQ also form an import corridor (`IF_<area>_corridor`), limited to the sum of that
  neighbor's tie limits.
- Neighboring systems: PJM, NEISO, IESO and HQ, each a `Source` that imports and exports up to its tie limits, at the
  prices set in `simulation.json`.
- Supply: fossil-fuel units (priced with weekly fuel prices), nuclear and hydrogen units (all three are ThermalStandard
  units in the model), hydro, wind, solar, storage and pumped storage, from the run's `config/gen/` tables.
- Load: four components (baseline, residential, commercial and EV) by zone, spread over the buses.
- Weather: the climate scenario and weather year set the load and renewable series and, as an option, hourly ratings
  of the interfaces and border lines.
- Outputs: dispatch, flows on branches, interfaces and ties, unserved energy by zone, curtailment and CO2 emissions.

## Journal reference

None yet.

## Data reference

The repository holds the inputs for one run and one weather year: the configuration in `runs/test_run/config/`, the
historical series for 1983 in `time_series/historical/`, the weekly fuel prices and the conductor table. Series for
other weather years and for the future climate scenarios, the TGW weather and the hourly tie limits come from outside
the repository.

- The network, generator and load configuration builds on nygrid2sienna, a translation into Sienna of the
  [NYgrid](https://github.com/AndersonEnergyLab-Cornell/NYgrid) model of the Anderson Energy Lab at Cornell.
  nygrid2sienna's README notes that the network does not represent the actual transmission network. For how its 2040
  renewable and load profiles were made, it points to Liu et al., "Heterogeneous Vulnerability of Zero-Carbon Power
  Grids under Climate-Technological Changes" ([arXiv:2307.15079](https://arxiv.org/abs/2307.15079)), and to the
  scripts in [ny-clcpa2050](https://github.com/AndersonEnergyLab-Cornell/ny-clcpa2050).
- The renewable and load series in `time_series/historical/` come from britols/sienna_ny; the repository does not
  document how they were made. The load model in `ny-load-model/` writes baseline, residential and commercial load
  series from NYISO's historical zonal load, NREL's ResStock and ComStock load profiles, and zonal temperatures that
  [acorn-julia](https://github.com/srikrishnan-lab/acorn-julia) computes from the TGW simulations (below); its README
  gives the commands. It has no EV component, so `load_ev_<YEAR>.csv` must come from another source.
- The fuel prices in `time_series/fuelPriceWeekly_2023.csv` are weekly, in $/MMBtu, for natural gas (zones A to E, F
  to I, J and K), fuel oils 2 and 6 (upstate and downstate) and coal, with 2019 dates. The repository does not
  document their source; `src/parsing_utils.jl` assigns the columns to zones and fuels as nygrid2sienna does. The
  hydrogen units' fuel price and heat rate are columns of `config/gen/hydrogen_config.csv`.
- Weather-dependent transmission ratings need hourly weather from the TGW simulations, which
  `preprocessing/make_ratings.py` reads from the directory given as `--source-arg root=<TGW directory>` (one folder
  per experiment, such as `historical_1980_2019`). The climate scenario names (`historical`, `rcp45cooler`, ...) are
  those of the TGW experiments.

  Jones, A. D., Rastogi, D., Vahmani, P., Stansfield, A., Reed, K., Thurber, T., Ullrich, P., and Rice, J. S. (2022).
  IM3/HyperFACETS Thermodynamic Global Warming (TGW) Simulation Datasets [Data set].
  https://doi.org/10.57931/1885756
- The conductor data in `preprocessing/data/conductor_types.csv` are `Data/Cablemodel.csv` from ny-clcpa2050.
- Hourly tie limits (`tie_limits_<YEAR>.csv`, for `"tie_limits": "hourly"`) are made outside this repository.

## Installation

### Dependencies

The model needs Julia 1.12 (`Manifest.toml` was written with Julia 1.12.6). The Python tools need Python 3.12 or
later. The shell run scripts need `jq`, and `run_simulation_parallel.sh` also needs GNU parallel.

The model's direct Julia dependencies are below, with the versions locked in `Manifest.toml`; it also uses the
standard libraries Dates and Logging.

| Package | Version | Repository Link | DOI |
|-------|---------|-----------------|-----|
| CSV.jl | 0.10.16 | https://github.com/JuliaData/CSV.jl | -- |
| DataFrames.jl | 1.8.1 | https://github.com/JuliaData/DataFrames.jl | -- |
| Gurobi.jl | 1.9.2 | https://github.com/jump-dev/Gurobi.jl | -- |
| HiGHS.jl | 1.22.2 | https://github.com/jump-dev/HiGHS.jl | -- |
| HydroPowerSimulations.jl | 0.14.3 | https://github.com/Sienna-Platform/HydroPowerSimulations.jl | -- |
| InfrastructureSystems.jl | 3.3.2 | https://github.com/Sienna-Platform/InfrastructureSystems.jl | -- |
| JSON.jl | 0.21.4 | https://github.com/JuliaIO/JSON.jl | -- |
| JuMP.jl | 1.30.0 | https://github.com/jump-dev/JuMP.jl | -- |
| MbedTLS_jll | 2.28.1010+0 | https://github.com/JuliaBinaryWrappers/MbedTLS_jll.jl | -- |
| PowerNetworkMatrices.jl | 0.19.0 | https://github.com/Sienna-Platform/PowerNetworkMatrices.jl | -- |
| PowerSimulations.jl | 0.33.5 | https://github.com/Sienna-Platform/PowerSimulations.jl | -- |
| PowerSystems.jl | 5.5.0 | https://github.com/Sienna-Platform/PowerSystems.jl | -- |
| StorageSystemsSimulations.jl | 0.15.1 | https://github.com/Sienna-Platform/StorageSystemsSimulations.jl | -- |
| TimeSeries.jl | 0.25.2 | https://github.com/JuliaStats/TimeSeries.jl | -- |

Gurobi.jl runs Gurobi 13.0.2 (from `Gurobi_jll`), which needs a license; HiGHS needs none.

These are the Python dependencies in `pyproject.toml`, with the versions locked in `uv.lock`:

| Package | Version | Repository Link | DOI |
|-------|---------|-----------------|-----|
| ipykernel | 7.2.0 | https://github.com/ipython/ipykernel | -- |
| jupyter | 1.1.1 | https://github.com/jupyter/jupyter | -- |
| matplotlib | 3.10.8 | https://github.com/matplotlib/matplotlib | -- |
| numpy | 2.4.4 | https://github.com/numpy/numpy | -- |
| ny-load-model | 0.1.0 (submodule at commit ec3f752) | https://github.com/vsrikrish/ny-load-model | -- |
| pandas | 3.0.2 | https://github.com/pandas-dev/pandas | -- |
| pyarrow | 24.0.0 | https://github.com/apache/arrow | -- |
| scipy | 1.17.1 | https://github.com/scipy/scipy | -- |
| seaborn | 0.13.2 | https://github.com/mwaskom/seaborn | -- |
| xarray | 2026.4.0 | https://github.com/pydata/xarray | -- |

### Instructions

There is no release yet, so install from a clone of the repository. The load model, `ny-load-model/`
([vsrikrish/ny-load-model](https://github.com/vsrikrish/ny-load-model)), is a git submodule: clone with

```
git clone --recurse-submodules https://github.com/vsrikrish/sienna_ny.git
```

or run `git submodule update --init` in an existing clone.

If you have a Gurobi license, save your `gurobi.lic` in your home directory before the installation. Without one, set
`"solver": "highs"` in the run's `simulation.json`.

To install the Julia packages, open `julia` in the repository root, enter package mode with `]`, then activate the
project and install the versions locked in `Manifest.toml`:

```julia
]
activate .
instantiate
```

To install the Python packages (for preprocessing, the analysis scripts and the load model), run `uv sync`. It also
installs the load model as the `ny_load_model` package. The Python tests run with `uv run --with pytest pytest tests`.

## Getting Started

### Repository structure

```
config.env                   run name and climate scenario for the run scripts
run_simulation.sh            runs each year of a run in turn
run_simulation_parallel.sh   runs years in parallel, one year per job
run_simulation*.ps1          the same two scripts for Windows
src/                         the model: FULL_SIMULATION.jl and the files it includes
runs/
    <run_name>/
        simulation.json      the run's parameters and options
        config/
            gen/             generator and storage tables
            grid/            buses, branches, interfaces and interconnects
            load/            how each load component is spread over the buses
        output/              results, one folder per year (not tracked by git)
time_series/
    fuelPriceWeekly_2023.csv
    <climate_scenario>/      hourly series, one file per series and year
preprocessing/               weather-dependent transmission ratings
ny-load-model/               the load model (git submodule)
scripts/                     analysis of results folders, and one-off cluster jobs
batch/                       batch runs on SLURM clusters and AWS Batch
tests/                       Python tests
```

### Set up a run

`config.env` defines the directories used by `./run_simulation.sh`:

- `RUN_NAME`: the run folder, `runs/<RUN_NAME>`;
- `CLIMATE_SCENARIO`: the series folder, `time_series/<CLIMATE_SCENARIO>`.

Leave the other variables in `config.env` as they are (a comment there marks them "Not recommended to change").

A test run is in `runs/test_run`. You can create as many runs as you like: copy `runs/test_run` and change it as
needed. A run has the generator, network and load tables in `config/gen`, `config/grid` and `config/load`, and the
parameters for `src/FULL_SIMULATION.jl` in `simulation.json` (below). The network tables in `config/grid` should
rarely change, apart from expanding connections.

`runs/test_run/simulation.json` sets `sim_years` to 1982 through 2018, but the repository's series cover 1983 only.
To run `test_run`, set `RUN_NAME="test_run"` in `config.env` and change `sim_years` to `1983`.

### Run the model

Run the simulation from the repository root:

```
./run_simulation.sh
```

`run_simulation.sh` calls `src/FULL_SIMULATION.jl` once for each year in `sim_years`. The script reads
`runs/<RUN_NAME>/simulation.json`; to use another file, pass its path: `./run_simulation.sh <simulation.json>`.

The model can also run in parallel, one year per job. `run_simulation_parallel.sh` takes the path to `simulation.json`
(`""` for the run's own) and the number of jobs, and runs the jobs with GNU parallel. To run 4 years in parallel:

```
./run_simulation_parallel.sh "" 4
```

### Run on Windows

From a command prompt in the repository root:

```
powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
powercfg /setactive SCHEME_MIN   # High performance
.\run_simulation.ps1
```

To run in parallel, from a command prompt:

```
cd <path to sienna_ny>
powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\run_simulation_parallel.ps1
```

`run_simulation_parallel.ps1` runs 8 jobs at once by default (`-Jobs` sets another number) and writes each year's log
to `<OUTPUT_DIR>\logs\year_<YEAR>.log`. Set Gurobi's threads with the `threads` key in `simulation.json` (see Known
issues).

On Windows the model needs the package `MbedTLS_jll`. `Project.toml` lists it (held at 2.28.1010 by its compat
entry), so `instantiate` installs it. To add it to an environment that lacks it, use package mode:

```julia
]
activate .
add MbedTLS_jll
```

or start Julia with the project and add it there:

```
julia --project=.
]
add MbedTLS_jll
```

### Run parameters in simulation.json

`src/FULL_SIMULATION.jl` reads these keys from `simulation.json`:

- `sim_years`: the years to simulate, as one year (`1983`), a list (`[1994, 2012, 2013]`) or a range
  (`{"start": 1982, "end": 2018}`).
- `horizon`: how many hours ahead each optimization looks (48 in `test_run`).
- `interval`: the hours from the start of one optimization to the start of the next (24 in `test_run`).
- `base_power`: Sienna's base power in MVA for the system and its generators (usually `100`).
- `load_scaling`: multipliers for the four load series in `time_series/<CLIMATE_SCENARIO>`: `base` for
  `load_baseline_<YEAR>.csv`, `res` for `load_resstock_<YEAR>.csv`, `com` for `load_comstock_<YEAR>.csv` and `ev` for
  `load_ev_<YEAR>.csv`.
- `interconnect_prices`: the cost of importing energy from the neighboring systems, in $/MWh, one price per system
  (the `interface` column of `config/grid/external_interconnects.csv`: PJM, NEISO, IESO, HQ), the same in every hour;
  a negative price is set to 0. Raise or lower them to test how much the results depend on imports. In `test_run`
  they are 50 $/MWh, below the hydrogen units' marginal cost (about 178 $/MWh), so the model uses imports, up to the
  tie limits and transmission limits, before the hydrogen units. The run prints the import prices and the hydrogen
  units' marginal costs at startup.
- `load_shed_penalty`: in $/MWh. With `zonal_shedding`, it is the cost of unserved load at the `Shed_<bus>` units;
  without `interface_penalty`, it also sets the cost of interface slack. Without `zonal_shedding`, unserved load falls
  to the PTDF reference bus (the network slack that PowerSimulations adds) at PowerSimulations' own fixed cost.
- `fuel_price_file`: the fuel price file, relative to the repository root: `time_series/fuelPriceWeekly_2023.csv` in
  `test_run`.

The remaining keys are optional, and each has the default given below. With every key at its default, the model is
britols/sienna_ny's. `src/network_options.jl` describes each option.

- `transmission_ratings`: `"static"` (default) or `"dynamic"`. `"dynamic"` scales the limits of the internal
  interfaces and the ratings of the lines that have their own rating (three border lines) by hourly ratios in
  `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv` (in `time_series/<CLIMATE_SCENARIO>`, from
  `preprocessing/make_ratings.py`).
- `tie_limits`: `"static"` (default) or `"hourly"`. `"hourly"` sets hourly tie limits (import and export caps per
  Source) from `tie_limits_<YEAR>.csv` (MW columns `<Source>_import` and `<Source>_export`).
- `export_price`: what an export earns, in $/MWh (default 0.01, so the model exports only output it cannot use in NY).
  The run warns if it is above the cheapest import price, because the model could then import power and export it
  again for a profit, to the same neighbor or another, up to the tie limits and transmission limits.
- `internal_interface_slack`: `false` makes `IF_1` to `IF_11` hard limits; the import corridors keep their slack.
  Default `true`.
- `interface_penalty`: the cost of interface slack, in $/MWh. Without it, `load_shed_penalty` is applied to a per-unit
  slack, so an overload costs `load_shed_penalty / base_power` $/MWh (50 $/MWh in `test_run`).
- `zonal_shedding`: `true` adds a `Shed_<bus>` unit at every load bus at `load_shed_penalty` $/MWh, so load can go
  unserved inside a zone when a binding interface limits that zone's imports. The `Shed_` units appear among the
  ThermalStandard results. Default `false`.
- `thermal_formulation`: `"basic_dispatch"` (default; every ThermalStandard unit, which includes the nuclear and
  hydrogen units, runs at or above Pmin), `"dispatch_no_min"` (continuous, 0 to Pmax) or `"basic_uc"` (on/off
  binaries). Use one of the last two when units should be able to produce nothing in some hours, such as a large gas
  fleet kept for reliability.
- `source_reservation`: `false` drops the binary variable that prevents a Source from importing and exporting in the
  same hour. Default `true`.
- `solver` (`"gurobi"`, the default, or `"highs"`), `mip_gap` (default 0.01), `time_limit` (seconds, default 10000)
  and `threads` (default: the solver's own).
- `start_step`, `max_steps`: simulate a window of the year, in steps of `interval` hours (`start_step` defaults to 1).
- `price_duals`: `true` records balance, branch and interface duals and writes `ptdf.csv` and
  `interface_branches.csv`; `scripts/nodal_prices.py` turns them into hourly nodal and zonal prices. Default `false`.

### Time series

A run's series are in `time_series/<CLIMATE_SCENARIO>`, where the climate scenario is one of `historical`,
`rcp45cooler`, `rcp45hotter`, `rcp85cooler` and `rcp85hotter`; each scenario changes the weather, so each has its own
series. Each weather year has these files:

- `hydro_<YEAR>.csv`, `solar_<YEAR>.csv` and `wind_<YEAR>.csv`: renewable output, by generator. The large hydro
  series (the Niagara and St. Lawrence plants) come from collaborators' process-based model, which includes the
  treaty and operating limits on New York's withdrawals;
- `load_baseline_<YEAR>.csv`, `load_resstock_<YEAR>.csv`, `load_comstock_<YEAR>.csv` and `load_ev_<YEAR>.csv`: the
  four load components, by zone;
- for the options that use them, `interface_ratings_<YEAR>.csv` and `line_ratings_<YEAR>.csv`, written by
  `preprocessing/make_ratings.py` (`uv run python -m preprocessing.make_ratings --help`; its docstring has examples),
  and `tie_limits_<YEAR>.csv`.

There is no leap day: every file has exactly 8760 rows. The renewable series are capacity factors: to recover a unit's
available generation, multiply its series by its Pmax in the run's `config/gen` tables. Because the series are
capacity factors, runs with different capacities can share them and differ only in Pmax; the hourly variability comes
from the weather, not the capacity.

> [!WARNING]
> The model labels every file in `time_series` with 2019 timestamps, whatever year it holds. For example, a run for
> the year 2000 reads the `_2000.csv` files and labels their hours with 2019 timestamps, so for the model it is always
> 2019.

The load model in `ny-load-model/` also writes the load configs (`config/load/`). Its baseline series are at the load
level of its last training year (2019 with the commands in its README), so `load_scaling` 1.0 for `base` keeps that
level. It writes the residential and commercial series either with the electrification level built in, with
`load_scaling` 1.0 for `res` and `com`, or at full adoption (level 1), with the levels in `load_scaling` (see
`ny-load-model/README.md`).

### Outputs

Each year's results are in `runs/<RUN_NAME>/output/<YEAR>/<RUN_NAME>_<YEAR>/results/`. When a year is run again into
the same output folder, PowerSimulations adds `-2`, `-3`, ... to `<RUN_NAME>_<YEAR>`.

Besides PowerSimulations' variable files and `optimizer_stats.csv`, each year's results folder holds `branches.csv`,
`branch_flows.csv`, `zone_flows.csv`, `ties.csv`, `interfaces.csv`, `unserved_by_zone.csv`, `unserved_by_bus.csv`,
`unserved_summary.csv`, `co2_by_unit.csv`, `co2_hourly_by_zone.csv`, `curtailment_by_unit.csv`,
`curtailment_hourly.csv`, `curtailment_summary.csv` and `timing.json`, and `shed_units.csv` when `zonal_shedding` is
true. The docstrings of `export_network_flows` and `export_curtailment` in `src/post_process.jl` describe every file
except `shed_units.csv` and `timing.json`.

Curtailment is available energy that the model did not use. For wind, utility-scale solar and large hydro, available
energy is the hourly capacity factor times Pmax, and curtailment is that minus dispatch. Distributed solar and small
hydro are not dispatched: `FULL_SIMULATION.jl` subtracts them from the bus loads before the optimization. In hours
when they exceed a zone's gross load, the zone's bus loads are set to 0 and the excess is lost. That loss appears
with type `behind_meter` in `curtailment_hourly.csv` and `curtailment_summary.csv`.

### Analysis scripts and batch runs

`scripts/plot_zone_flows.py` draws a week of zone-to-zone flows. For comparing results folders,
`scripts/compare_runs.py` gives yearly totals side by side, `scripts/shed_compare.py` lists shedding events by zone
and the interfaces at a limit during shedding, and `scripts/pockets.py` finds the groups of zones that binding limits
(interfaces and branch ratings) cut off from each other. Each script's docstring gives its usage.

`batch/` runs sets of jobs on Hopper (the Srikrishnan lab's SLURM cluster), Spiedie (Binghamton) and AWS Batch
(see `batch/README.md`); `scripts/hopper/` holds the one-off Hopper scripts for line ratings and timing.

## Neighboring systems

The model does not represent the generation and load of the neighboring systems, because its inputs have no data on
their supply and demand. Each neighbor works like a generator with no ramp or Pmin constraints. Exports are a last
resort to absorb excess supply (overgeneration), not a way to earn revenue. The simulation needs the flexibility of
exports: under the default `thermal_formulation`, every ThermalStandard unit (the fossil-fuel, nuclear and hydrogen
units) runs at or above its Pmin, and when load is below their combined output at Pmin, the problem is infeasible
without exports.

## Known issues

- The results path is long. For example, for the year 1982 of a run named `nyserda_clean_historical` it is
  `runs/nyserda_clean_historical/output/1982/nyserda_clean_historical_1982/results`.
- The `-GurobiThreads` option of `run_simulation_parallel.ps1` sets the environment variable `GUROBI_THREADS`, which
  `src/FULL_SIMULATION.jl` does not read, so it does not change Gurobi's threads.

## Contribution Guidelines

To propose a change, open a pull request at https://github.com/vsrikrish/sienna_ny.

## API Reference

There is no API documentation site. The code is documented in its files:

- `src/network_options.jl`: the `simulation.json` options this fork adds, with their defaults, and docstrings for the
  functions that attach hourly ratings and tie limits and add the `Shed_` units;
- `src/FULL_SIMULATION.jl`: the steps that build and solve a year, with comments;
- `src/post_process.jl`: docstrings for the output files;
- `preprocessing/`: module docstrings;
- `preprocessing/ratings.py`: the rating method and how it differs from ny-clcpa2050's MATLAB code;
- `preprocessing/make_ratings.py`: the command line, with examples;
- `batch/README.md`, and the docstrings of `batch/manifest.py` (the spec keys) and the other batch scripts;
- `scripts/*.py`: each script's docstring;
- `ny-load-model/README.md`: the load model.
