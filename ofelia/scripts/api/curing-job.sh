#!/bin/sh
# Curing Dashboard – the one scheduler script. Ofelia runs it once at each run minute (job "curing");
# it works out from the clock (container timezone IST) which jobs are due and runs them in order:
#
#   sync  :05, :35     Curing Sheet + Sioplas drum sheet -> dashboard, then the rules, which queue the WhatsApp alerts
#   sfg   :20, :50     SFG Dashboard API (factory LAN) -> table sfg_production: the drums received on the Sioplas lines
#   w6    :45          "Boiler reading missed": a shift that ended with no boiler reading / tank reading
#   w3    :50          "Curing Log not updated" watch (after sfg in the same run)
#   w7    08:15        daily MD summary (the job itself sends at most one a day)
#
# A minute added here must be added to the schedule of job "curing" in ofelia/config.ini too.
# By hand:  curing-job.sh sync w3   runs those jobs now, whatever the time.
#
# Every job except sfg is  POST $CURING_SERVER/api/jobs/<job>  (app/api/jobs/[job]/route.ts).
# sfg first reads the SFG API here, because Vercel cannot reach the factory LAN, then POSTs the rows.
# A failing job does not stop the others; the run fails at the end if any job failed
# (missing env, bad API key, non-200, or success=false).
#
# Env (set in the ofelia container, not committed):
#   CURING_SERVER    base URL of the app, e.g. https://curing-dashboard.vercel.app (no trailing slash)
#   CURING_API_KEY   must match CURING_API_KEY on the app (Vercel env vars)
#   SFG_API          optional, base URL of the SFG API (default below)
set -eu

: "${CURING_SERVER:?CURING_SERVER is not set in the ofelia container}"
: "${CURING_API_KEY:?CURING_API_KEY is not set in the ofelia container}"

body=/tmp/curing-job-body.json
raw=/tmp/curing-sfg-raw.json
trap 'rm -f "$raw" "$body"' EXIT

# Credential probe: GET authenticates but does NOT run the job.
# 60 s: the first call after idle waits for the Vercel function and Neon to wake up.
probe() {
  out=$(wget -qO- -T 60 --header "x-api-key: ${CURING_API_KEY}" "$1" || true)
  case "$out" in
    *'"auth":"ok"'*) return 0 ;;
    *) echo "ERROR: credential probe failed for $1"; echo "$out"; return 1 ;;
  esac
}

# POST the file $2 to $1. -T 300 matches the route's maxDuration (a sync takes about 50 s).
# --post-file, not --post-data: the sfg body is larger than one command-line argument may be.
post() {
  echo "POST $1 ($(wc -c < "$2") bytes)"
  reply=$(wget -qO- -T 300 \
    --header 'Content-Type: application/json' \
    --header "x-api-key: ${CURING_API_KEY}" \
    --post-file "$2" \
    "$1") || { echo "ERROR: POST $1 failed"; return 1; }
  echo "$reply"
  if echo "$reply" | grep -q '"success": *false'; then echo "ERROR: $1 reported success=false"; return 1; fi
}

run_api() {
  url="${CURING_SERVER}/api/jobs/$1"
  probe "$url" || return 1
  printf '{}' > "$body"
  post "$url" "$body"
}

run_sfg() {
  api="${SFG_API:-http://192.168.1.190:8090}"
  url="${CURING_SERVER}/api/jobs/sfg"
  # The API has no filter, only limit/offset: the whole table (about 12,000 rows, 6 MB) comes in one call.
  wget -qO "$raw" -T 120 "${api}/oracle_itx_recent?limit=100000" || { echo "ERROR: ${api} did not answer"; return 1; }
  case "$(head -c 2 "$raw")" in
    '[{') : ;;
    *) echo "ERROR: ${api}/oracle_itx_recent did not answer with a list of rows"; head -c 300 "$raw"; return 1 ;;
  esac
  # One JSON object per line, keep the Sioplas godowns (1-4), join again. This only makes the
  # POST small (Vercel takes 4.5 MB at most); the app checks every row itself. The same godown
  # codes are in services/sfg-sync.ts. If a value ever holds "},{" the body stops being valid
  # JSON and the app answers 400, so this cannot store a wrong row.
  {
    printf '{"rows":['
    sed -e 's/^\[//' -e 's/\]$//' -e 's/},{/}\n{/g' "$raw" \
      | { grep -E '"GODOWN_CODE":"G0(246|276|379|399)"' || true; } \
      | tr '\n' ',' | sed 's/,$//'
    printf ']}'
  } > "$body"
  probe "$url" || return 1
  post "$url" "$body"
}

# The jobs due at this minute (the table at the top).
due() {
  m=$(date +%M)
  h=$(date +%H)
  case "$m" in
    05 | 35) echo sync ;;
    20) echo sfg ;;
    45) echo w6 ;;
    50) echo sfg w3 ;;
    15) if [ "$h" = 08 ]; then echo w7; fi ;;
  esac
}

jobs="$*"
[ -n "$jobs" ] || jobs=$(due)
[ -n "$jobs" ] || { echo "Nothing due at $(date +%H:%M)"; exit 0; }

failed=""
for job in $jobs; do
  echo "== curing job $job"
  if [ "$job" = sfg ]; then run_sfg || failed="$failed $job"; else run_api "$job" || failed="$failed $job"; fi
done

if [ -n "$failed" ]; then echo "ERROR: curing job(s) failed:$failed"; exit 1; fi
echo "OK: curing job(s) $jobs completed"
