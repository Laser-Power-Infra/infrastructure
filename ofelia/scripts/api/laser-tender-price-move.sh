#!/bin/sh
# Usage: laser-tender-price-move.sh  -- POSTs to $LASER_TENDER_SERVER/api/scheduler/quote-price-move
# Quotation price-move trigger: reads today's aluminium price (Circulars, DAILY RM RATES,
# "Alumimium"), closes quotations that have an ERP contract, then mails the party on a
# 2% rise (withdrawal + revised quotation) or 2% fall (discount) for each open Firm quotation.
# Mails go through n8n from enquiry@laser. Each move is mailed once: re-running is safe.
#
# Env (set in the ofelia container, not committed):
#   LASER_TENDER_SERVER    base URL of the app, e.g. http://laser-tender:4173
#   LASER_TENDER_API_KEY   must match WORKER_API_KEY on the app
set -eu

: "${LASER_TENDER_SERVER:?LASER_TENDER_SERVER is not set in the ofelia container}"
: "${LASER_TENDER_API_KEY:?LASER_TENDER_API_KEY is not set in the ofelia container}"

url="${LASER_TENDER_SERVER}/api/scheduler/quote-price-move"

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

echo "POST $url"
body=$(wget -qO- -T 600 \
  --header 'Content-Type: application/json' \
  --header "x-api-key: ${LASER_TENDER_API_KEY}" \
  --post-data '{}' \
  "$url")

echo "$body"

# The route returns 200 even when the run fails (stale price, mail error), so check the body.
if echo "$body" | grep -q '"success": *false'; then
  echo "ERROR: laser-tender price-move run reported success=false"
  exit 1
fi

echo "OK: laser-tender price-move run completed"
