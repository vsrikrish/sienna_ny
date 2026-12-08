#!/usr/bin/env bash
# Submit a batch manifest as SLURM array jobs on a site described by batch/sites/<site>.env.
#
# Usage: batch/slurm/submit.sh <site> <manifest.csv> [--array=RANGES] [other sbatch options]
#   batch/slurm/submit.sh hopper batch/examples/genx_lc_htp.csv
#   batch/slurm/submit.sh hopper manifest.csv --array=3,7-9      # resubmit some jobs (ranges from batch/collect.py)
#
# Every task runs batch/slurm/job.sbatch on one manifest row; at most THROTTLE run at once. Manifests longer than
# CHUNK rows (default 1000, under SLURM's default MaxArraySize of 1001) are submitted as several arrays with an
# offset, each starting when the one before it has finished, so THROTTLE holds for the whole manifest. --array takes
# manifest row numbers, so it works only for rows below MaxArraySize.
set -euo pipefail
[ $# -ge 2 ] || { sed -n 2,11p "$0"; exit 1; }
BATCH_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SITE_NAME="$1"
MANIFEST="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
shift 2
# shellcheck source=/dev/null
source "$BATCH_DIR/sites/$SITE_NAME.env"

ARRAY=""
EXTRA=()
for arg in "$@"; do
    case "$arg" in
        --array=*) ARRAY="${arg#--array=}" ;;
        *) EXTRA+=("$arg") ;;
    esac
done
N=$(( $(wc -l < "$MANIFEST") - 1 ))
CHUNK=${CHUNK:-1000}
mkdir -p "$LOG_DIR"
NAME="sienna-$(basename "$MANIFEST" .csv)"

submit() {   # $1 array ranges, $2 offset, $3 job id to wait for (or empty); prints the new job id
    sbatch --parsable --job-name="$NAME" --partition="$PARTITION" ${ACCOUNT:+--account="$ACCOUNT"} \
        --nodes=1 --ntasks=1 --cpus-per-task="$CPUS_PER_TASK" --mem="$MEM" --time="$TIME" \
        --array="$1%$THROTTLE" --output="$LOG_DIR/%x_%A_%a.out" ${3:+--dependency=afterany:$3} \
        --export=ALL,BATCH_DIR="$BATCH_DIR",SITE_NAME="$SITE_NAME",MANIFEST="$MANIFEST",OFFSET="$2" \
        ${EXTRA[@]+"${EXTRA[@]}"} "$BATCH_DIR/slurm/job.sbatch"
}

if [ -n "$ARRAY" ]; then
    echo "job $(submit "$ARRAY" 0 "")"
else
    prev=""
    for (( start = 0; start < N; start += CHUNK )); do
        end=$(( start + CHUNK < N ? start + CHUNK : N ))
        prev=$(submit "0-$(( end - start - 1 ))" "$start" "$prev")
        echo "job $prev: rows $start-$(( end - 1 ))"
    done
fi
echo "submitted $NAME on $SITE_NAME: ${ARRAY:-$N jobs}, at most $THROTTLE at once; logs in $LOG_DIR"
