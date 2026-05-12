#!/usr/bin/env bash
# run_simulation.sh — Parse and simulate each year sequentially.
# Usage: ./run_simulation.sh [config_path]

# prevents errors in a pipeline from being masked
set -euo pipefail 

#Load configuration variables like $PROJECT_DIR and $RUN_NAME
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
export PROJECT_DIR
source "$PROJECT_DIR/config.env"

# ${1:-...} lets override the config from command line e.g.: ./run_simulation.sh other_config.json
CONFIG="${1:-$RUN_DIR/simulation.json}"

export JULIA_PROJECT="$PROJECT_DIR"

# Read sim_years from config and expand to a list
case "$(jq -r '.sim_years | type' "$CONFIG")" in
    number) SIM_YEARS=$(jq -r '.sim_years' "$CONFIG") ;;
    array)  SIM_YEARS=$(jq -r '.sim_years[]' "$CONFIG") ;;
    object) SIM_YEARS=$(seq $(jq -r '.sim_years.start' "$CONFIG") \
                            $(jq -r '.sim_years.end'   "$CONFIG")) ;;
esac


echo "Simulation years: $SIM_YEARS"
echo ""

for YEAR in $SIM_YEARS; do
    echo "=== Year $YEAR ==="
    julia "$SRC_DIR/FULL_SIMULATION.jl" "$CONFIG" "$YEAR"
    #julia "$SRC_DIR/SystemParsing.jl" "$CONFIG" "$YEAR"
    #julia "$SRC_DIR/SystemSimulation.jl" "$CONFIG" "$YEAR"
done

echo "=== All years complete ==="
