#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  run_fibypass_resource_sampler.sh [options]

Options:
  --root PATH             Output directory root (default: /tmp/fibypass_resource_usage_<ts>)
  --csv PATH              Sample CSV path (default: <root>/samples.csv)
  --summary-csv PATH      Summary CSV path (default: <root>/summary.csv)
  --phase LABEL           Phase label written to CSV, e.g. idle|steady_state|burst_update
  --scale N               Scale label written to CSV, e.g. 1584
  --pid PID               fpm-agent PID (default: auto-detect with pgrep -xo fpm-agent)
  --admin-base URL        Agent admin base URL (default: http://127.0.0.1:2621)
  --samples N             Number of samples to collect (default: 1)
  --interval-ms N         Sampling interval in ms (default: 1000)
  --http-timeout-sec N    Per-request timeout in seconds (default: 5)
  --append                Append to existing CSV files without rewriting headers
  -h, --help              Show this help

Outputs:
  samples.csv columns:
    ts_unix_ns,ts_iso,phase,scale_n,pid,vmrss_kb,vmsize_kb,vmhwm_kb,active_workers,workers_listed,executors,goroutines_total

  summary.csv columns:
    start_iso,end_iso,phase,scale_n,pid,samples,interval_ms,vmrss_kb_avg,vmrss_kb_max,vmsize_kb_avg,vmsize_kb_max,vmhwm_kb_max,active_workers_avg,active_workers_max,workers_listed_max,executors_last,goroutines_avg,goroutines_max

Examples:
  sudo ./run_fibypass_resource_sampler.sh --phase idle --scale 1584 --samples 10 --interval-ms 1000
  sudo ./run_fibypass_resource_sampler.sh --phase burst_update --scale 1584 --samples 30 --interval-ms 500 --append
EOF
}

ROOT="/tmp/fibypass_resource_usage_$(date +%Y%m%d_%H%M%S)"
CSV=""
SUMMARY_CSV=""
PHASE="unknown"
SCALE_N=""
PID=""
ADMIN_BASE_URL="http://127.0.0.1:2621"
SAMPLES=1
INTERVAL_MS=1000
HTTP_TIMEOUT_SEC=5
APPEND=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --csv) CSV=$2; shift 2 ;;
    --summary-csv) SUMMARY_CSV=$2; shift 2 ;;
    --phase) PHASE=$2; shift 2 ;;
    --scale) SCALE_N=$2; shift 2 ;;
    --pid) PID=$2; shift 2 ;;
    --admin-base) ADMIN_BASE_URL=$2; shift 2 ;;
    --samples) SAMPLES=$2; shift 2 ;;
    --interval-ms) INTERVAL_MS=$2; shift 2 ;;
    --http-timeout-sec) HTTP_TIMEOUT_SEC=$2; shift 2 ;;
    --append) APPEND=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage >&2; exit 1 ;;
  esac
done

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing command: $1" >&2
    exit 1
  }
}

need_cmd awk
need_cmd curl
need_cmd date
need_cmd pgrep
need_cmd python3
need_cmd sed

[[ ${ROOT:0:1} == "/" ]] || { echo "--root must be an absolute path" >&2; exit 1; }
[[ -z "$CSV" || ${CSV:0:1} == "/" ]] || { echo "--csv must be an absolute path" >&2; exit 1; }
[[ -z "$SUMMARY_CSV" || ${SUMMARY_CSV:0:1} == "/" ]] || { echo "--summary-csv must be an absolute path" >&2; exit 1; }
[[ "$SAMPLES" =~ ^[0-9]+$ ]] || { echo "--samples must be an integer" >&2; exit 1; }
[[ "$INTERVAL_MS" =~ ^[0-9]+$ ]] || { echo "--interval-ms must be an integer" >&2; exit 1; }
[[ "$HTTP_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || { echo "--http-timeout-sec must be an integer" >&2; exit 1; }
[[ -z "$PID" || "$PID" =~ ^[0-9]+$ ]] || { echo "--pid must be an integer" >&2; exit 1; }
(( SAMPLES > 0 )) || { echo "--samples must be > 0" >&2; exit 1; }
(( INTERVAL_MS > 0 )) || { echo "--interval-ms must be > 0" >&2; exit 1; }
(( HTTP_TIMEOUT_SEC > 0 )) || { echo "--http-timeout-sec must be > 0" >&2; exit 1; }

if [[ -z "$CSV" ]]; then
  CSV="$ROOT/samples.csv"
fi
if [[ -z "$SUMMARY_CSV" ]]; then
  SUMMARY_CSV="$ROOT/summary.csv"
fi

mkdir -p "$ROOT"
mkdir -p "$(dirname -- "$CSV")" "$(dirname -- "$SUMMARY_CSV")"

if [[ -z "$PID" ]]; then
  PID="$(pgrep -xo fpm-agent || true)"
fi
[[ -n "$PID" ]] || { echo "Could not auto-detect fpm-agent PID; pass --pid explicitly" >&2; exit 1; }
[[ -r "/proc/$PID/status" ]] || { echo "Cannot read /proc/$PID/status" >&2; exit 1; }

sample_header='ts_unix_ns,ts_iso,phase,scale_n,pid,vmrss_kb,vmsize_kb,vmhwm_kb,active_workers,workers_listed,executors,goroutines_total'
summary_header='start_iso,end_iso,phase,scale_n,pid,samples,interval_ms,vmrss_kb_avg,vmrss_kb_max,vmsize_kb_avg,vmsize_kb_max,vmhwm_kb_max,active_workers_avg,active_workers_max,workers_listed_max,executors_last,goroutines_avg,goroutines_max'

if (( ! APPEND )); then
  if [[ ! -s "$CSV" ]]; then
    printf '%s\n' "$sample_header" >"$CSV"
  fi
  if [[ ! -s "$SUMMARY_CSV" ]]; then
    printf '%s\n' "$summary_header" >"$SUMMARY_CSV"
  fi
else
  if [[ ! -e "$CSV" ]]; then
    printf '%s\n' "$sample_header" >"$CSV"
  elif [[ ! -s "$CSV" ]]; then
    printf '%s\n' "$sample_header" >"$CSV"
  fi
  if [[ ! -e "$SUMMARY_CSV" ]]; then
    printf '%s\n' "$summary_header" >"$SUMMARY_CSV"
  elif [[ ! -s "$SUMMARY_CSV" ]]; then
    printf '%s\n' "$summary_header" >"$SUMMARY_CSV"
  fi
fi

read_proc_field_kb() {
  local pid=$1
  local field=$2
  awk -v key="$field" '$1 == key ":" { print $2; found=1; exit } END { if (!found) print "" }' "/proc/$pid/status"
}

fetch_workers_json() {
  curl -fsS --max-time "$HTTP_TIMEOUT_SEC" "$ADMIN_BASE_URL/admin/fpm/workers"
}

fetch_executors_json() {
  curl -fsS --max-time "$HTTP_TIMEOUT_SEC" "$ADMIN_BASE_URL/admin/fpm/executors"
}

fetch_goroutines_total() {
  local first_line
  first_line="$(curl -fsS --max-time "$HTTP_TIMEOUT_SEC" "$ADMIN_BASE_URL/debug/pprof/goroutine?debug=1" | sed -n '1p')"
  sed -n 's/.*total \([0-9][0-9]*\).*/\1/p' <<<"$first_line"
}

parse_workers_snapshot() {
  python3 -c 'import json,sys; data=json.load(sys.stdin); workers=data.get("workers", []); print("{} {}".format(int(data.get("active_connections", -1)), len(workers)))'
}

parse_executors_snapshot() {
  python3 -c 'import json,sys; data=json.load(sys.stdin); print(int(data.get("summary", {}).get("count", -1)))'
}

avg_fmt() {
  local sum=$1
  local count=$2
  awk -v s="$sum" -v c="$count" 'BEGIN { printf "%.2f", s / c }'
}

sleep_interval() {
  awk -v ms="$INTERVAL_MS" 'BEGIN { printf "%.3f", ms / 1000.0 }'
}

sum_vmrss=0
max_vmrss=0
sum_vmsize=0
max_vmsize=0
max_vmhwm=0
sum_active_workers=0
max_active_workers=0
max_workers_listed=0
executors_last=0
sum_goroutines=0
max_goroutines=0
start_iso=""
end_iso=""

for ((i = 1; i <= SAMPLES; i++)); do
  ts_unix_ns="$(date +%s%N)"
  ts_iso="$(date --iso-8601=seconds)"
  [[ -n "$start_iso" ]] || start_iso="$ts_iso"

  vmrss_kb="$(read_proc_field_kb "$PID" "VmRSS")"
  vmsize_kb="$(read_proc_field_kb "$PID" "VmSize")"
  vmhwm_kb="$(read_proc_field_kb "$PID" "VmHWM")"
  [[ -n "$vmrss_kb" ]] || { echo "VmRSS not found in /proc/$PID/status" >&2; exit 1; }
  [[ -n "$vmsize_kb" ]] || { echo "VmSize not found in /proc/$PID/status" >&2; exit 1; }
  [[ -n "$vmhwm_kb" ]] || { echo "VmHWM not found in /proc/$PID/status" >&2; exit 1; }

  read -r active_workers workers_listed < <(fetch_workers_json | parse_workers_snapshot)
  executors_last="$(fetch_executors_json | parse_executors_snapshot)"
  goroutines_total="$(fetch_goroutines_total)"
  [[ -n "$goroutines_total" ]] || { echo "Could not parse goroutine count from pprof" >&2; exit 1; }

  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$ts_unix_ns" \
    "$ts_iso" \
    "$PHASE" \
    "$SCALE_N" \
    "$PID" \
    "$vmrss_kb" \
    "$vmsize_kb" \
    "$vmhwm_kb" \
    "$active_workers" \
    "$workers_listed" \
    "$executors_last" \
    "$goroutines_total" >>"$CSV"

  sum_vmrss=$((sum_vmrss + vmrss_kb))
  (( vmrss_kb > max_vmrss )) && max_vmrss=$vmrss_kb
  sum_vmsize=$((sum_vmsize + vmsize_kb))
  (( vmsize_kb > max_vmsize )) && max_vmsize=$vmsize_kb
  (( vmhwm_kb > max_vmhwm )) && max_vmhwm=$vmhwm_kb
  sum_active_workers=$((sum_active_workers + active_workers))
  (( active_workers > max_active_workers )) && max_active_workers=$active_workers
  (( workers_listed > max_workers_listed )) && max_workers_listed=$workers_listed
  sum_goroutines=$((sum_goroutines + goroutines_total))
  (( goroutines_total > max_goroutines )) && max_goroutines=$goroutines_total
  end_iso="$ts_iso"

  if (( i < SAMPLES )); then
    sleep "$(sleep_interval)"
  fi
done

printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
  "$start_iso" \
  "$end_iso" \
  "$PHASE" \
  "$SCALE_N" \
  "$PID" \
  "$SAMPLES" \
  "$INTERVAL_MS" \
  "$(avg_fmt "$sum_vmrss" "$SAMPLES")" \
  "$max_vmrss" \
  "$(avg_fmt "$sum_vmsize" "$SAMPLES")" \
  "$max_vmsize" \
  "$max_vmhwm" \
  "$(avg_fmt "$sum_active_workers" "$SAMPLES")" \
  "$max_active_workers" \
  "$max_workers_listed" \
  "$executors_last" \
  "$(avg_fmt "$sum_goroutines" "$SAMPLES")" \
  "$max_goroutines" >>"$SUMMARY_CSV"

echo "samples_csv=$CSV"
echo "summary_csv=$SUMMARY_CSV"
