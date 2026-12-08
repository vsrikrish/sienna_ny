#!/bin/bash
# One SLURM array task: run manifest row SLURM_ARRAY_TASK_ID + OFFSET with batch/job.py, inside the batch image
# (Singularity or Apptainer) or, with CONTAINER_RUNTIME=none, with a Julia 1.12 and uv installed outside the image.
# Submitted by batch/slurm/submit.sh, which passes BATCH_DIR, SITE_NAME, MANIFEST and OFFSET.
set -euo pipefail
# shellcheck source=/dev/null
source "$BATCH_DIR/sites/$SITE_NAME.env"
for m in ${MODULES:-}; do module load "$m"; done
export SITE DATA_ROOT RESULTS_ROOT SCRATCH SOLVER_DEFAULT SOLVER_THREADS
export PACK_FLOAT32="${PACK_FLOAT32:-0}"
ARGS=(--manifest "$MANIFEST" --index "$SLURM_ARRAY_TASK_ID" --offset "${OFFSET:-0}")
echo "$(date '+%Y-%m-%dT%H:%M:%S') $SITE_NAME task $SLURM_ARRAY_TASK_ID (offset ${OFFSET:-0}) on $(hostname)"

case "$CONTAINER_RUNTIME" in
    none)
        export CODE_ROOT="${CODE_ROOT:-$DATA_ROOT}" JULIA_CMD="${JULIA_CMD:-julia}"
        exec uv run --script "$BATCH_DIR/job.py" "${ARGS[@]}"
        ;;
    singularity|apptainer)
        BINDS="$DATA_ROOT,$(dirname "$MANIFEST"),$SCRATCH"
        case "$RESULTS_ROOT" in
            s3://*) ;;
            *) mkdir -p "$RESULTS_ROOT"; BINDS="$BINDS,$RESULTS_ROOT" ;;
        esac
        # Gurobi's license (the gurobi module sets GRB_LICENSE_FILE); the container's Gurobi 13 binaries use it
        if [ -n "${GRB_LICENSE_FILE:-}" ]; then BINDS="$BINDS,$(dirname "$GRB_LICENSE_FILE")"; fi
        # --cleanenv keeps the host's modules (LD_LIBRARY_PATH and so on) out; pass only what job.py and Gurobi read
        for v in SITE DATA_ROOT RESULTS_ROOT SCRATCH SOLVER_DEFAULT SOLVER_THREADS PACK_FLOAT32 GRB_LICENSE_FILE; do
            if [ -n "${!v:-}" ]; then export "SINGULARITYENV_$v=${!v}" "APPTAINERENV_$v=${!v}"; fi
        done
        exec "$CONTAINER_RUNTIME" exec --cleanenv --bind "$BINDS" "$SIF" \
            python3 /opt/sienna_ny/batch/job.py "${ARGS[@]}"
        ;;
    *)
        echo "unknown CONTAINER_RUNTIME $CONTAINER_RUNTIME"; exit 1
        ;;
esac
