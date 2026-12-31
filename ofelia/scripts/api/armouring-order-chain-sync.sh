#!/bin/sh
# Usage: armouring-order-chain-sync.sh  -- POSTs to $ARMOURING_APP_SERVER/api/jobs/order-chain
# Copies into the armouring dashboard's database, read-only towards every source:
#   - the sales chain (contracts, MCs, production orders, offers, inspections) from the SFG Data API
#   - the ERP item master (PPT_ITEM_MAST), for Factory › Material in
#   - the Spooling Production Log sheet: lots, Bobbin Status (counts, owned) and the Bobbin Log
# then matches order-copy mails and saved steel coils again.
#
# The route answers non-2xx when any part fails (the reply names which); wget then exits non-zero and the job fails.
#
# Env (set in the ofelia container, not committed) – the same two as armouring-cards-sync.sh:
#   ARMOURING_APP_SERVER    base URL of the armouring dashboard
#   ARMOURING_JOB_SECRET    must match JOB_SECRET on the app
set -eu

: "${ARMOURING_APP_SERVER:?ARMOURING_APP_SERVER is not set in the ofelia container}"
: "${ARMOURING_JOB_SECRET:?ARMOURING_JOB_SECRET is not set in the ofelia container}"

url="${ARMOURING_APP_SERVER}/api/jobs/order-chain"

# Cheap credential probe first: GET authenticates but does NOT run the job.
probe=$(wget -qO- -T 30 --header "Authorization: Bearer ${ARMOURING_JOB_SECRET}" "${url}" || true)
case "$probe" in
  *'"auth":"ok"'*) : ;;
  *)
    echo "ERROR: credential probe failed for $url"
    echo "$probe"
    exit 1
    ;;
esac

echo "POST $url (secret length ${#ARMOURING_JOB_SECRET})"
body=$(wget -qO- -T 300 \
  --header 'Content-Type: application/json' \
  --header "Authorization: Bearer ${ARMOURING_JOB_SECRET}" \
  --post-data '{}' \
  "$url") || {
  echo "ERROR: armouring order-chain sync failed (non-2xx from $url; the reply or the app log has the reason)"
  exit 1
}

echo "$body"

if echo "$body" | grep -q '"ok": *false'; then
  echo "ERROR: armouring order-chain sync reported ok=false for a part (see the body above)"
  exit 1
fi

echo "OK: armouring order-chain sync completed"
