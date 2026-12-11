#!/bin/bash
# Timing with Gurobi for one full year (1983, historical) of two cases:
#   base: upstream sienna_ny's model (none of this fork's options set);
#   new:  dynamic ratings, hourly tie limits, hard internal interfaces, zonal shedding, interface_penalty 5000 $/MWh.
#
# Inputs for the new case, in time_series/historical/:
#   interface_ratings_1983.csv, line_ratings_1983.csv   from scripts/hopper/ratings_tgw.sbatch
#                         (--array=83 historical <TGW directory>)
#   tie_limits_1983.csv   hourly import and export caps per Source (MW columns <Source>_import, <Source>_export),
#                         made outside this repository (the runs that use it set "tie_limits": "hourly")
#
# Submit from the repository root on Hopper (logs/ must exist):
#   mkdir -p logs
#   module load gurobi/13.0.0                                # sets GRB_LICENSE_FILE, which the job inherits
#   sbatch --array=0-1 scripts/hopper/timing.sbatch          # 0: base, 1: new
#
# Each task writes runs/timing_<case>/output/1983/.../results/, including timing.json (build and execute wall time,
# total solve time) and optimizer_stats.csv (per-step solve time and MIP gap).
# Environment: SOURCE_RUN (run whose config/ and simulation.json to start from; default test_run).
# Needs Julia 1.12 (the Manifest was resolved with 1.12.6), Gurobi and jq.
#SBATCH --job-name=sienna-timing
#SBATCH --partition=normal
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=8
#SBATCH --mem=48G
#SBATCH --time=48:00:00
#SBATCH --output=logs/%x_%A_%a.out
set -euo pipefail
: "${GRB_LICENSE_FILE:?load the Gurobi module (module load gurobi/13.0.0) before sbatch}"

CASES=(base new)
CASE="${CASES[${SLURM_ARRAY_TASK_ID:?submit as an array job: --array=0-1}]}"
SOURCE_RUN="${SOURCE_RUN:-test_run}"
THREADS=$(( ${SLURM_CPUS_PER_TASK:-2} / 2 ))   # SLURM counts each physical core as two CPUs on Hopper

export PROJECT_DIR="$PWD"
export RUN_NAME="timing_${CASE}"
export CLIMATE_SCENARIO=historical
export TIMESERIES_DIR="$PROJECT_DIR/time_series/$CLIMATE_SCENARIO"
export RUN_DIR="$PROJECT_DIR/runs/$RUN_NAME"
export OUTPUT_DIR="$RUN_DIR/output"
export JULIA_PROJECT="$PROJECT_DIR"
export JULIA_NUM_THREADS=1

mkdir -p "$OUTPUT_DIR"
ln -sfn "$PROJECT_DIR/runs/$SOURCE_RUN/config" "$RUN_DIR/config"

case "$CASE" in
    base) OPTIONS='{}' ;;
    new)  OPTIONS='{"transmission_ratings": "dynamic", "tie_limits": "hourly", "internal_interface_slack": false,
                    "zonal_shedding": true, "interface_penalty": 5000}' ;;
esac
jq --argjson o "$OPTIONS" --argjson t "$THREADS" \
    '. + $o + {sim_years: 1983, solver: "gurobi", threads: $t}' \
    "$PROJECT_DIR/runs/$SOURCE_RUN/simulation.json" > "$RUN_DIR/simulation.json"

echo "case $CASE, $THREADS solver threads, config:"
cat "$RUN_DIR/simulation.json"
# Hopper's gcc 9.3 module puts an old libgfortran on LD_LIBRARY_PATH, which Julia's HDF5 library cannot use
# ("GFORTRAN_10 not found"). Julia brings its own compiler libraries and Gurobi.jl its own Gurobi library, so
# Julia needs nothing from it; GRB_LICENSE_FILE is all it takes from the Gurobi module.
unset LD_LIBRARY_PATH
julia "$PROJECT_DIR/src/FULL_SIMULATION.jl" "$RUN_DIR/simulation.json" 1983
