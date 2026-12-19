#!/bin/sh
# Usage: data-service-run.sh <job>  -- runs one data_service job (a name in its jobs.json) and waits for it to end.
# data_service records the run with trigger "ofelia", and its dashboard shows it. The ofelia job fails when the run
# fails or times out, or when data_service refuses it (script turned off, already running, unknown job, bad key).
# A script in dry mode on the dashboard does a dry run here too.
#
# To move a job to data_service, change its existing entry in config.ini (keep the schedule), never add a second one;
# a job no ofelia entry runs today (a Windows task, say) gets a new entry once its old trigger is off:
#   command = sh /scripts/api/data-service-run.sh armouring-ted-sync-dockets
# Not armouring-cards-sync: ofelia's entry calls the app's route, which also runs runClub; it stays on the route.
#
# Env (set in the ofelia container, not committed):
#   DATA_SERVICE_API_KEY   must match RUNNER_API_KEY in data_service's .env.production
#   DATA_SERVICE_SERVER    optional, default http://data-service:8080 (the container on the infra network)
set -eu

: "${1:?usage: data-service-run.sh <job>}"
: "${DATA_SERVICE_API_KEY:?DATA_SERVICE_API_KEY is not set in the ofelia container}"

url="${DATA_SERVICE_SERVER:-http://data-service:8080}/jobs/$1/run?wait=1&trigger=ofelia"

echo "POST $url"
# The answer comes when the run ends, so -T outlasts the longest job (timeout_secs in jobs.json, 2700 s at most).
# -t 1: never retry, a retry would ask for a second run.
body=$(wget -qO- -T 3600 -t 1 \
  --header "x-api-key: ${DATA_SERVICE_API_KEY}" \
  --post-data '' \
  "$url") || {
  echo "ERROR: data_service refused or lost the run of $1 (turned off, already running, unknown job or bad key: see its dashboard)"
  exit 1
}

echo "$body"

if ! echo "$body" | grep -q '"status": *"success"'; then
  echo "ERROR: $1 did not succeed"
  exit 1
fi

echo "OK: $1 completed"
