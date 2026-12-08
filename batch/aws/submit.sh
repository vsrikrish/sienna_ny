#!/usr/bin/env bash
# Submit a batch manifest to AWS Batch (the queue and job definition from batch/aws/stack.yaml).
#
# Usage: batch/aws/submit.sh <manifest.csv> s3://<bucket>[/prefix]
#
# Expects the inputs under <prefix>/data/ (runs/ and time_series/, e.g. from
#   aws s3 sync runs/ s3://<bucket>/data/runs/ --exclude "*/output/*"
#   aws s3 sync time_series/ s3://<bucket>/data/time_series/
# ) and uploads the manifest to <prefix>/manifests/. One array job runs every row (AWS Batch allows up to 10,000), and
# the jobs write their results to <prefix>/results/. Check them with
#   batch/collect.py --manifest <manifest.csv> --results s3://<bucket>[/prefix]/results
set -euo pipefail
[ $# -eq 2 ] || { sed -n 2,11p "$0"; exit 1; }
MANIFEST="$1"
PREFIX="${2%/}"
QUEUE="${QUEUE:-sienna-batch}"
JOBDEF="${JOBDEF:-sienna-batch}"
N=$(( $(wc -l < "$MANIFEST") - 1 ))
NAME="$(basename "$MANIFEST" .csv)"
aws s3 cp "$MANIFEST" "$PREFIX/manifests/$NAME.csv"
ARRAY=()
if [ "$N" -gt 1 ]; then ARRAY=(--array-properties "size=$N"); fi     # Batch arrays need at least 2 jobs
aws batch submit-job --job-name "sienna-$NAME" --job-queue "$QUEUE" --job-definition "$JOBDEF" \
    ${ARRAY[@]+"${ARRAY[@]}"} \
    --parameters "manifest=$PREFIX/manifests/$NAME.csv" \
    --container-overrides "environment=[{name=DATA_ROOT,value=$PREFIX/data},{name=RESULTS_ROOT,value=$PREFIX/results}]"
echo "submitted sienna-$NAME: $N jobs to $QUEUE"
