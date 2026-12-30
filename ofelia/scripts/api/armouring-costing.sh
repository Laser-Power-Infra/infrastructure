#!/bin/sh
# Usage: armouring-costing.sh  -- each enquiry docket's costing Excel, for the armouring dashboard (hosted on Vercel).
#
#   1. links   POST $ARMOURING_APP_SERVER/api/jobs/tender-costing: the costing links people put in the Google Sheets.
#   2. search  The costing Excel files on the office share are listed here, because Vercel cannot reach the share, and
#              the listing is POSTed to /api/jobs/costing-files. The app answers with the file of each docket that still
#              has no link, one "<row id><TAB><path>" per line.
#   3. upload  Each of those files is POSTed to /api/jobs/costing-files?upload=1. The app puts it in Google Drive and
#              stores the Drive link on the docket, so the dashboard can show it.
#
# Endpoints: armouring-dashboard app/api/jobs/tender-costing/route.ts and app/api/jobs/costing-files/route.ts
# (logic in lib/tender/costing-files.ts). A docket that has a link is never asked for again, so a re-run sends nothing.
# A failed step 1 or a failed file does not stop the rest; the run fails at the end if anything failed.
#
# Env (set in the ofelia container, not committed):
#   ARMOURING_APP_SERVER    base URL of the armouring dashboard, e.g. https://armouring.example.com
#   ARMOURING_JOB_SECRET    must match JOB_SECRET on the app
#   COSTING_DIR             optional, the costing folder of the share as mounted in this container (default below)
set -eu

: "${ARMOURING_APP_SERVER:?ARMOURING_APP_SERVER is not set in the ofelia container}"
: "${ARMOURING_JOB_SECRET:?ARMOURING_JOB_SECRET is not set in the ofelia container}"

dir="${COSTING_DIR:-/mnt/costing/COSTING & INVOLVEMENT}"
url="${ARMOURING_APP_SERVER}/api/jobs/costing-files"
auth="Authorization: Bearer ${ARMOURING_JOB_SECRET}"
list=/tmp/armouring-costing-list.$$
picks=/tmp/armouring-costing-picks.$$
body=/tmp/armouring-costing-body.$$
trap 'rm -f "$list" "$picks" "$body"' EXIT
failed=0

# Cheap credential probe first: GET authenticates but does NOT run the job.
# 60 s: the first call after idle waits for the Vercel function and the database to wake up.
probe=$(wget -qO- -T 60 --header "$auth" "$url" || true)
case "$probe" in
  *'"auth":"ok"'*) : ;;
  *)
    echo "ERROR: credential probe failed for $url"
    echo "$probe"
    exit 1
    ;;
esac

# 1. The links from the Google Sheets. -T 300 matches the route's maxDuration.
echo "POST ${ARMOURING_APP_SERVER}/api/jobs/tender-costing"
reply=$(wget -qO- -T 300 \
  --header 'Content-Type: application/json' \
  --header "$auth" \
  --post-data '{}' \
  "${ARMOURING_APP_SERVER}/api/jobs/tender-costing" || true)
echo "$reply"
if ! echo "$reply" | grep -q '"success": *true'; then
  echo "ERROR: the costing links were not refreshed from the sheets (the app log has the reason)"
  failed=1
fi

# 2. The costing Excel files on the share (about a minute for some 1,700 files), paths relative to $dir.
if [ ! -d "$dir" ]; then
  echo "ERROR: $dir is not there (the costing share must be mounted in the ofelia container)"
  exit 1
fi
(cd "$dir" && find . -type f \( -iname '*cost*.xlsx' -o -iname '*cost*.xls' \)) > "$list"
echo "$(wc -l < "$list") costing Excel files on the share"
if [ ! -s "$list" ]; then
  echo "ERROR: no costing Excel file found under $dir"
  exit 1
fi
wget -qO "$picks" -T 300 \
  --header 'Content-Type: text/plain' \
  --header "$auth" \
  --post-file "$list" \
  "$url" || {
  echo "ERROR: the listing was not accepted by $url (the app log has the reason)"
  exit 1
}
echo "$(wc -l < "$picks") files to upload"

# 3. One file per call. base64, because this wget cannot post bytes (it stops at the first zero byte).
tab=$(printf '\t')
sent=0
while IFS="$tab" read -r id path; do
  [ -n "$id" ] || continue
  if { printf '%s\t%s\n' "$id" "$path"; base64 "$dir/$path"; } > "$body" \
    && wget -qO- -T 300 --header 'Content-Type: text/plain' --header "$auth" --post-file "$body" "$url?upload=1" > /dev/null; then
    sent=$((sent + 1))
    echo "uploaded: $path"
  else
    failed=$((failed + 1))
    echo "ERROR: not uploaded: $path"
  fi
done < "$picks"

echo "$sent uploaded"
if [ "$failed" -ne 0 ]; then
  echo "ERROR: armouring costing finished with failures (see above; the app log has the reasons)"
  exit 1
fi
echo "OK: armouring costing completed"
