#!/bin/sh
# Usage: armouring-enquiry-followup.sh  -- POSTs to $ARMOURING_APP_SERVER/api/jobs/enquiry-followup
# WhatsApp enquiry follow-up of the armouring dashboard: each allocated person gets ONE
# enquiry with an editable field still empty (Purchase first) and a link to its form. The same docket
# goes again on every run until every field is filled, then the next one.
# The app puts the messages on the "notifications" queue (its RABBITMQ_URL).
#
# The route answers non-2xx when a message was not accepted by the queue; wget then exits
# non-zero and the job fails. People without a phone are only listed (noPhone).
#
# Env (set in the ofelia container, not committed):
#   ARMOURING_APP_SERVER    base URL of the armouring dashboard
#   ARMOURING_JOB_SECRET    must match JOB_SECRET on the app
set -eu

: "${ARMOURING_APP_SERVER:?ARMOURING_APP_SERVER is not set in the ofelia container}"
: "${ARMOURING_JOB_SECRET:?ARMOURING_JOB_SECRET is not set in the ofelia container}"

url="${ARMOURING_APP_SERVER}/api/jobs/enquiry-followup"

echo "POST $url (secret length ${#ARMOURING_JOB_SECRET})"
body=$(wget -qO- -T 120 \
  --header 'Content-Type: application/json' \
  --header "Authorization: Bearer ${ARMOURING_JOB_SECRET}" \
  --post-data '{}' \
  "$url") || {
  echo "ERROR: enquiry follow-up failed (non-2xx from $url; the app log has the reason)"
  exit 1
}

echo "$body"

if echo "$body" | grep -q '"ok": *false'; then
  echo "ERROR: enquiry follow-up reported ok=false"
  exit 1
fi

echo "OK: enquiry follow-up completed"
