#!/bin/sh
# Usage: data-service-run.sh <job> [<job>...]  -- runs data_service jobs (names in its jobs.json) one after another,
# waiting for each to end. Like the Windows tender task, a failed job does not stop the ones after it; the ofelia job
# fails at the end if any of them failed, timed out, or was refused (script turned off, already running, unknown job,
# bad key). data_service records each run with trigger "ofelia", and its dashboard shows it.
# A script in dry mode on the dashboard does a dry run here too.
#
# Moving a job to data_service (since 21-Dec-26): it first gets its own "ds-<job>" entry in config.ini while it is in
# dry mode, beside its old trigger, which keeps doing the real work. When its dry runs look right, untick Dry run on
# the dashboard and switch off the old trigger the same day (or two real runs write twice).
#
# Env (set in the ofelia container, not committed):
#   DATA_SERVICE_API_KEY   must match RUNNER_API_KEY in data_service's .env.production
#   DATA_SERVICE_SERVER    optional, default http://data-service:8080 (the container on the infra network)
set -eu

: "${1:?usage: data-service-run.sh <job> [<job>...]}"
: "${DATA_SERVICE_API_KEY:?DATA_SERVICE_API_KEY is not set in the ofelia container}"

failed=""
for job in "$@"; do
  url="${DATA_SERVICE_SERVER:-http://data-service:8080}/jobs/$job/run?wait=1&trigger=ofelia"
  echo "POST $url"
  # The answer comes when the run ends, so -T outlasts the longest job (timeout_secs in jobs.json, 2700 s at most).
  # -t 1: never retry, a retry would ask for a second run.
  if ! body=$(wget -qO- -T 3600 -t 1 \
    --header "x-api-key: ${DATA_SERVICE_API_KEY}" \
    --post-data '' \
    "$url"); then
    echo "ERROR: data_service refused or lost the run of $job (turned off, already running, unknown job or bad key: see its dashboard)"
    failed="$failed $job"
    continue
  fi
  echo "$body"
  if echo "$body" | grep -q '"status": *"success"'; then
    echo "OK: $job completed"
  else
    echo "ERROR: $job did not succeed"
    failed="$failed $job"
  fi
done

if [ -n "$failed" ]; then
  echo "FAILED:$failed"
  exit 1
fi
