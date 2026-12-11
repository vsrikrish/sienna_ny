#!/bin/bash
# Hourly interface and line rating ratios from TGW weather, one ACORN year per array task.
#
# Submit from the repository root on Hopper (logs/ must exist). The array index is the ACORN year minus 1900, since
# SLURM rejects indices at or above its MaxArraySize (1001 by default):
#   mkdir -p logs
#   sbatch --array=83 scripts/hopper/ratings_tgw.sbatch historical <TGW directory>          # 1983, the test year
#   sbatch --array=82-118%10 scripts/hopper/ratings_tgw.sbatch historical <TGW directory>   # 1982-2018
#   sbatch --array=82-118%10 scripts/hopper/ratings_tgw.sbatch rcp85cooler <TGW directory>
#
# Writes time_series/<climate>/interface_ratings_<year>.csv, line_ratings_<year>.csv, ratings_<year>_branches.csv and
# ratings_<year>_summary.csv, named by the ACORN year (1982-2018). TGW's rcp85cooler run replays the 1980-2019 weather
# in 2020-2059, so ACORN year <year> uses TGW year <year> + 40 from rcp85cooler_2020_2059.
# <TGW directory> holds one folder per TGW experiment (historical_1980_2019, rcp85cooler_2020_2059, ...).
# Environment: RUN (run whose config/grid to use; default test_run).
#SBATCH --job-name=tgw-ratings
#SBATCH --partition=normal
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=2
#SBATCH --mem=24G
#SBATCH --time=03:00:00
#SBATCH --output=logs/%x_%A_%a.out
set -euo pipefail

CLIMATE="${1:?give the climate: historical or rcp85cooler}"
RUN="${RUN:-test_run}"
TGW_ROOT="${2:?give the TGW directory, which holds one folder per experiment}"
INDEX="${SLURM_ARRAY_TASK_ID:?submit as an array job, e.g. --array=83 for 1983}"
LABEL=$((1900 + INDEX))

case "$CLIMATE" in
    historical)  SCENARIO_YEARS=historical_1980_2019;  WEATHER_YEAR=$LABEL ;;
    rcp85cooler) SCENARIO_YEARS=rcp85cooler_2020_2059; WEATHER_YEAR=$((LABEL + 40)) ;;
    *) echo "unknown climate $CLIMATE"; exit 1 ;;
esac

echo "ACORN year $LABEL, $CLIMATE: TGW $SCENARIO_YEARS weather year $WEATHER_YEAR, grid runs/$RUN/config/grid"
uv run --with netcdf4 python -m preprocessing.make_ratings \
    --grid "runs/$RUN/config/grid" --out-dir "time_series/$CLIMATE" \
    --source tgw --source-arg "root=$TGW_ROOT" --source-arg "scenario_years=$SCENARIO_YEARS" \
    --year "$WEATHER_YEAR" --label "$LABEL"
