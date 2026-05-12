#!/usr/bin/env bash
# run_simulation_parallel.sh — Parse and simulate years in parallel via GNU parallel.
# Usage: ./run_simulation_parallel.sh [config_path] [jobs]
# ./run_simulation_parallel.sh "" 4 
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
export PROJECT_DIR
source "$PROJECT_DIR/config.env"

CONFIG="${1:-$RUN_DIR/simulation.json}"
JOBS="${2:-4}"

export JULIA_PROJECT="$PROJECT_DIR"

case "$(jq -r '.sim_years | type' "$CONFIG")" in
    number) SIM_YEARS=$(jq -r '.sim_years' "$CONFIG") ;;
    array)  SIM_YEARS=$(jq -r '.sim_years[]' "$CONFIG") ;;
    object) SIM_YEARS=$(seq $(jq -r '.sim_years.start' "$CONFIG") \
                            $(jq -r '.sim_years.end'   "$CONFIG")) ;;
esac

echo "Simulation years: $SIM_YEARS"
echo "Parallel jobs: $JOBS"
echo ""

echo "$SIM_YEARS" | parallel -j "$JOBS" --line-buffer \
    "echo '=== Year {} ==='; julia '$SRC_DIR/FULL_SIMULATION.jl' '$CONFIG' {}"

echo "=== All years complete ==="
