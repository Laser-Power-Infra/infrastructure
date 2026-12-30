#!/bin/sh
# Curing Dashboard – the one scheduler script. Ofelia runs it once an hour at :30 (job "curing"),
# and each run does these jobs in order (container timezone IST):
#
#   sfg   SFG Dashboard API (factory LAN) -> table sfg_production: the drums received on the Sioplas lines,
#         and the unload time of a drum (ERP "Entered" time, or the uploaded time of its Work-on-Grid entry),
#         and the ERP stock of the Sioplas 4 WIP godown, which the transfer card reads
#   sync  Curing Sheet + Sioplas drum sheet -> dashboard, then the rules, which queue the WhatsApp alerts
#   w6    "Boiler reading missed": a shift that ended with no boiler reading / tank reading
#   w3    "Curing Log not updated" watch
#   w7    daily MD summary – only in the 08:30 run (the job itself sends at most one a day)
#   w8    weekly Boiler Temp Log summary – only in the 08:30 run (the job itself sends once, for last Monday–Sunday)
#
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

# Per-run names: the 10-minute card run (job "curing-card") can overlap the hourly run.
body=/tmp/curing-job-body.$$.json
raw=/tmp/curing-sfg-raw.$$.json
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
    printf '],"grid":['
    # Work-on-Grid production entries (about 5,000 rows, 8 MB): only id, date and uploaded_time go on,
    # for every row. The id is the drum's Grid entry ID and the uploaded time its unload time; the app
    # picks the drums. A row the pattern cannot read is left out, so the body stays valid JSON.
    # If this table does not answer, the ERP rows above are still posted.
    if wget -qO "$raw" -T 120 "${api}/grid_production?limit=100000"; then
      sed -e 's/},{/}\n{/g' "$raw" \
        | sed -n 's/^.*"date":"\([0-9-]*\)".*"id":"\([0-9]*\)".*"uploaded_time":"\([0-9: -]*\)".*$/{"id":"\2","date":"\1","uploaded_time":"\3"}/p' \
        | tr '\n' ',' | sed 's/,$//'
    else
      echo "WARN: ${api}/grid_production did not answer; unload times from Work-on-Grid are skipped in this run" >&2
    fi
    printf ']'
    # ERP stock report (about 24,000 rows): the rows of the Sioplas 4 WIP godown go on as they are. They are
    # what stands at Kharagpur now, by drum, for the transfer card. "stock" is sent only when the table
    # answered with rows, so the app never takes "no answer" for "no stock".
    if wget -qO "$raw" -T 120 "${api}/oracle_894e5742?limit=100000" && [ "$(head -c 2 "$raw")" = '[{' ]; then
      printf ',"stock":['
      sed -e 's/^\[//' -e 's/\]$//' -e 's/},{/}\n{/g' "$raw" \
        | { grep '"GODOWN_CODE":"G0399"' || true; } \
        | tr '\n' ',' | sed 's/,$//'
      printf ']'
    else
      echo "WARN: ${api}/oracle_894e5742 (ERP stock report) did not answer; the transfer card keeps the stock of the last run" >&2
    fi
    # Party and order for the transfer card (MD's mapping, 09-Dec-2026): the HT core production-order rows and the
    # stage lines of the Kharagpur HODs. Sent only when both tables answered; without them the card says "to confirm".
    ord="$(mktemp)"
    if wget -qO "$ord" -T 120 "${api}/oracle_prod_ord_ag_open_mc?limit=100000" && [ "$(head -c 2 "$ord")" = '[{' ] \
      && wget -qO "$raw" -T 120 "${api}/input_api?limit=100000" && [ "$(head -c 2 "$raw")" = '[{' ]; then
      printf ',"orders":['
      sed -e 's/^\[//' -e 's/\]$//' -e 's/},{/}\n{/g' "$ord" \
        | { grep '"SFG_LEVEL_4_NAME":"CORE INSULATED HT"' || true; } \
        | tr '\n' ',' | sed 's/,$//'
      printf '],"lines":['
      sed -e 's/^\[//' -e 's/\]$//' -e 's/},{/}\n{/g' "$raw" \
        | { grep -iE '"hod":"(kamalesh|mukesh sharma)' || true; } \
        | tr '\n' ',' | sed 's/,$//'
      printf ']'
    else
      echo "WARN: ${api} order tables did not answer; the transfer card shows party and order as to confirm" >&2
    fi
    rm -f "$ord"
    printf '}'
  } > "$body"
  probe "$url" || return 1
  post "$url" "$body"
}

# Every hourly run: all jobs; the MD summary and the weekly boiler summary only in the 08:xx run.
jobs="$*"
if [ -z "$jobs" ]; then
  jobs="sfg sync w6 w3"
  if [ "$(date +%H)" = 08 ]; then jobs="$jobs w7 w8"; fi
fi

failed=""
for job in $jobs; do
  echo "== curing job $job"
  if [ "$job" = sfg ]; then run_sfg || failed="$failed $job"; else run_api "$job" || failed="$failed $job"; fi
done

if [ -n "$failed" ]; then echo "ERROR: curing job(s) failed:$failed"; exit 1; fi
echo "OK: curing job(s) $jobs completed"
