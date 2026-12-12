#!/bin/sh
# Usage: laser-tender-allocation-reminder.sh  -- POSTs to $LASER_TENDER_SERVER/api/scheduler/allocation-reminder
# WhatsApps each allocated person (laser-tender table tender_assignee) the dockets
# whose Status is empty, one enquiry week per run. The app only publishes to
# RabbitMQ; the notification-service sends. People without a phone are listed
# in "noPhone" and do not fail the job.
#
# Env (set in the ofelia container, not committed):
#   LASER_TENDER_SERVER    base URL of the app, e.g. http://laser-tender:4173
#   LASER_TENDER_API_KEY   must match WORKER_API_KEY on the app
set -eu

: "${LASER_TENDER_SERVER:?LASER_TENDER_SERVER is not set in the ofelia container}"
: "${LASER_TENDER_API_KEY:?LASER_TENDER_API_KEY is not set in the ofelia container}"

url="${LASER_TENDER_SERVER}/api/scheduler/allocation-reminder"

# Cheap credential probe first: GET authenticates but does NOT run the job.
probe=$(wget -qO- -T 30 --header "x-api-key: ${LASER_TENDER_API_KEY}" "${url}" || true)
case "$probe" in
  *'"auth":"ok"'*) : ;;
  *)
    echo "ERROR: credential probe failed for $url"
    echo "$probe"
    exit 1
    ;;
esac

body=$(wget -qO- -T 120 \
  --header 'Content-Type: application/json' \
  --header "x-api-key: ${LASER_TENDER_API_KEY}" \
  --post-data '{}' \
  "$url")

echo "$body"

# The route returns 200 even when a publish fails, so check the body.
if echo "$body" | grep -q '"success": *false'; then
  echo "ERROR: laser-tender allocation reminder reported success=false"
  exit 1
fi

echo "OK: laser-tender allocation reminder sent"
