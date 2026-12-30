#!/bin/sh
# Usage: pbg-docket-tracking-sync.sh  -- POSTs to $GMD_APP_SERVER/api/scheduler/pbg-docket-tracking
# Sends every PBG courier docket still on its way to tender automation's tracking queue.
#
# Light job: one table read and a few RabbitMQ messages. Runs every 2 hours (ofelia `@every 2h`).
# The statuses come back later on /api/webhook/docket-tracking, not in this call.
#
# Failure modes, all of which must fail the job:
#   - Non-200: wget itself exits non-zero, and `set -e` aborts the script.
#   - 200 whose body reports success=false (RabbitMQ not reachable, or the client ID / RABBITMQ_URL
#     not set on the app): caught by the grep below.
#
# Env (set in the ofelia container, not committed):
#   GMD_APP_SERVER      base URL of this app, e.g. http://gmd-quotation-process:4570
#   GMD_SYNC_API_KEY    must match GMD_SYNC_API_KEY on the app
set -eu

# Fail loudly when the secret is missing, rather than sending an empty
# `x-api-key:` header and getting back an opaque 401.
: "${GMD_APP_SERVER:?GMD_APP_SERVER is not set in the ofelia container}"
: "${GMD_SYNC_API_KEY:?GMD_SYNC_API_KEY is not set in the ofelia container}"

# No trailing slash — the app runs with the default trailingSlash:false, so
# a trailing slash would cost a 308 redirect hop before reaching the handler.
url="${GMD_APP_SERVER}/api/scheduler/pbg-docket-tracking"

# Cheap credential probe first: GET authenticates but does NOT queue anything.
probe=$(wget -qO- -T 30 --header "x-api-key: ${GMD_SYNC_API_KEY}" "${url}" || true)
case "$probe" in
  *'"auth":"ok"'*) : ;;
  *)
    echo "ERROR: credential probe failed for $url"
    echo "$probe"
    exit 1
    ;;
esac

echo "POST $url (key length ${#GMD_SYNC_API_KEY})"
body=$(wget -qO- -T 60 \
  --header 'Content-Type: application/json' \
  --header "x-api-key: ${GMD_SYNC_API_KEY}" \
  --post-data '{}' \
  "$url")

echo "$body"

if echo "$body" | grep -q '"success": *false'; then
  echo "ERROR: pbg docket tracking reported success=false"
  exit 1
fi

echo "OK: pbg docket tracking queued"
