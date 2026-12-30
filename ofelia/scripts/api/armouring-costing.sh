#!/bin/sh
# Usage: armouring-costing.sh  -- the costing Excel of each enquiry docket, for the armouring dashboard
# (armouring-dashboard README "Costing files"; app/api/jobs/tender-costing, app/api/jobs/costing-files).
#   1. the app refreshes each docket's costing link from the Google Sheets
#   2. the names of the costing Excel files on the office share go to the app; it answers which
#      file belongs to which docket that still has no link
#   3. each such file goes to the app, which puts it in Google Drive and saves the link on the docket
# A docket that has a link is not asked for again, so a second run uploads nothing.
# The app is on Vercel and cannot read the share; that is why the files are sent from here.
#
# Env (set in the ofelia container, not committed):
#   ARMOURING_APP_SERVER    base URL of the armouring dashboard
#   ARMOURING_JOB_SECRET    must match JOB_SECRET on the app
#   COSTING_DIR             the "COSTING & INVOLVEMENT" folder; default /mnt/costing (the costing volume)
set -eu

: "${ARMOURING_APP_SERVER:?ARMOURING_APP_SERVER is not set in the ofelia container}"
: "${ARMOURING_JOB_SECRET:?ARMOURING_JOB_SECRET is not set in the ofelia container}"

dir="${COSTING_DIR:-/mnt/costing}"
url="${ARMOURING_APP_SERVER}/api/jobs/costing-files"
auth="Authorization: Bearer ${ARMOURING_JOB_SECRET}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Cheap credential probe first: GET authenticates but does NOT run the job.
probe=$(wget -qO- -T 30 --header "$auth" "$url" || true)
case "$probe" in
  *'"auth":"ok"'*) : ;;
  *)
    echo "ERROR: credential probe failed for $url"
    echo "$probe"
    exit 1
    ;;
esac

# The app looks in the docket's year folder first, so the year folders must be the top level here.
if ! ls -d "$dir"/20[0-9][0-9]-[0-9][0-9] >/dev/null 2>&1; then
  echo "ERROR: $dir/<year folder such as 2025-26> is not there (the costing share must be mounted at $dir: docker compose up -d ofelia)"
  exit 1
fi

# 1. Links from the sheets. A failure here does not stop the file search.
sheets=$(wget -qO- -T 300 --header 'Content-Type: application/json' --header "$auth" --post-data '{}' \
  "${ARMOURING_APP_SERVER}/api/jobs/tender-costing" || true)
echo "$sheets"
case "$sheets" in
  *'"success":true'*) sheets_ok=1 ;;
  *) sheets_ok=0; echo "WARNING: the costing links were not refreshed from the sheets" ;;
esac

# 2. The listing: paths relative to the share, one per line.
(cd "$dir" && find . -type f \( -iname '*cost*.xlsx' -o -iname '*cost*.xls' \)) > "$tmp/listing"
echo "$(wc -l < "$tmp/listing") costing Excel files on the share"
wget -qO "$tmp/picks" -T 300 --header 'Content-Type: text/plain; charset=utf-8' --header "$auth" \
  --post-file "$tmp/listing" "$url" || {
  echo "ERROR: the app did not take the listing (non-2xx from $url; the app log has the reason)"
  exit 1
}
echo "$(wc -l < "$tmp/picks") files to upload"

# 3. One request per file: "<row id><TAB><path>", then the file in base64.
tab=$(printf '\t')
sent=0
failed=0
while IFS="$tab" read -r id path; do
  [ -n "$id" ] && [ -n "$path" ] || continue
  { printf '%s\t%s\n' "$id" "$path"; base64 "$dir/$path"; } > "$tmp/body"
  if wget -qO- -T 300 --header 'Content-Type: text/plain; charset=utf-8' --header "$auth" \
    --post-file "$tmp/body" "${url}?upload=1" >/dev/null; then
    sent=$((sent + 1))
  else
    failed=$((failed + 1))
    echo "not uploaded: $path"
  fi
done < "$tmp/picks"

echo "$sent uploaded"
if [ "$failed" -gt 0 ] || [ "$sheets_ok" -eq 0 ]; then
  echo "ERROR: armouring costing finished with $failed files not uploaded (the app log has the reason)"
  exit 1
fi
echo "OK: armouring costing completed"
