#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  run_sharpd_scale_sweep.sh [options]

Options:
  --root PATH            Output directory root (default: /tmp/sharpd_scale_sweep_<ts>)
  --sizes LIST           Comma-separated sizes (default: 100,200,400,500,800,1000,1200,1400,1584,1600)
  --repeats N            Repeats per size (default: 10)
  --targets N            Active containers per run (default: 100)
  --count N              Routes per active container (default: 10000)
  --jobs N               Parallel vtysh workers (default: 16)
  --start-ip A.B.C.D     First route prefix (default: 20.0.0.0)
  --nexthop A.B.C.D|auto  Nexthop address or "auto" for per-container gateway (default: auto)
  --pick MODE            Target selection mode: first|random (default: first)
  --seed N               Random seed when --pick random
  --table N              Optional zebra table id
  --instance N           Optional zapi instance id
  --readiness-jobs N     Parallel readiness checks (default: 32)
  --repair-attempts N    Max readiness repair attempts (default: 3)
  --readiness-stabilize-retries N  Retries after repair/final check to absorb zebra startup races (default: 5)
  --readiness-stabilize-sleep N    Seconds between stabilize retries (default: 2)
  --name-regex REGEX     Container regex for readiness count (default: ^S[0-9]+_[0-9]+$)
  --post-remove-retries N  Post-remove verify retries (default: 10)
  --post-remove-sleep N    Seconds between post-remove retries (default: 1)
  --post-remove-mode MODE  Post-remove verify mode: sample|full-range (default: full-range)
  --fib-probe            Enable bpftrace fib_table_insert probe for accurate kernel install measurement (default)
  --no-fib-probe         Disable bpftrace fib probe, use wall time only
  --fib-idle-ms N        Idle ms before fib probe auto-exits (default: 5000)
  --fib-max-sec N        Max seconds for fib probe (default: 300)
  --fib-proto LIST       Comma-separated route protocols to trace (default: 194 for sharpd)
  --start-clean          Run delNet.sh once before the sweep when incremental mode is used
  --clean-between-sizes  Run delNet.sh before each size to restore a fresh baseline (default)
  --incremental-between-sizes  Reuse the previous size's live topology instead of cleaning between sizes
  --require-exact-container-count  Fail if live container count does not equal requested size (default)
  --allow-inexact-container-count  Keep running even if live container count differs from requested size
  -h, --help             Show this help

Outputs:
  - runs.csv: per-run throughput and validation result
  - stats.csv: aggregate metrics per size
  - progress.log: build and run progress
  - s<size>/run<k>/*: raw install/remove/readiness/post-remove artifacts
EOF
  exit 1
}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

BUILD_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/build_constellation_parallel_netonly.sh"
READY_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/check_frr_readiness.sh"
REPAIR_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/stop_frr.sh"
INJECT_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/sharp_inject_routes.sh"
DELNET_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/delNet.sh"
FIB_WINDOW_TMPL="$SCRIPT_DIR/baseline_fib_window.bt.tmpl"

ROOT="/tmp/sharpd_scale_sweep_$(date +%Y%m%d_%H%M%S)"
SIZE_LIST="100,200,400,500,800,1000,1200,1400,1584,1600"
REPEATS=10
ACTIVE_TARGETS=100
ROUTES_PER_TARGET=10000
INJECT_JOBS=16
START_IP="20.0.0.0"
NEXTHOP="auto"
PICK_MODE="first"
SEED=""
TABLE=""
INSTANCE=""
READINESS_JOBS=32
REPAIR_ATTEMPTS=3
READINESS_STABILIZE_RETRIES=5
READINESS_STABILIZE_SLEEP=2
NAME_REGEX='^S[0-9]+_[0-9]+$'
START_CLEAN=0
CLEAN_BETWEEN_SIZES=1
REQUIRE_EXACT_CONTAINER_COUNT=1
POST_REMOVE_RETRIES=10
POST_REMOVE_SLEEP=1
POST_REMOVE_MODE="full-range"
FIB_PROBE_ENABLED=1
FIB_IDLE_MS=5000
FIB_MAX_SEC=300
FIB_PROTO="194"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --sizes) SIZE_LIST=$2; shift 2 ;;
    --repeats) REPEATS=$2; shift 2 ;;
    --targets) ACTIVE_TARGETS=$2; shift 2 ;;
    --count) ROUTES_PER_TARGET=$2; shift 2 ;;
    --jobs) INJECT_JOBS=$2; shift 2 ;;
    --start-ip) START_IP=$2; shift 2 ;;
    --nexthop) NEXTHOP=$2; shift 2 ;;
    --pick) PICK_MODE=$2; shift 2 ;;
    --seed) SEED=$2; shift 2 ;;
    --table) TABLE=$2; shift 2 ;;
    --instance) INSTANCE=$2; shift 2 ;;
    --readiness-jobs) READINESS_JOBS=$2; shift 2 ;;
    --repair-attempts) REPAIR_ATTEMPTS=$2; shift 2 ;;
    --readiness-stabilize-retries) READINESS_STABILIZE_RETRIES=$2; shift 2 ;;
    --readiness-stabilize-sleep) READINESS_STABILIZE_SLEEP=$2; shift 2 ;;
    --name-regex) NAME_REGEX=$2; shift 2 ;;
    --post-remove-retries) POST_REMOVE_RETRIES=$2; shift 2 ;;
    --post-remove-sleep) POST_REMOVE_SLEEP=$2; shift 2 ;;
    --post-remove-mode) POST_REMOVE_MODE=$2; shift 2 ;;
    --fib-probe) FIB_PROBE_ENABLED=1; shift ;;
    --no-fib-probe) FIB_PROBE_ENABLED=0; shift ;;
    --fib-idle-ms) FIB_IDLE_MS=$2; shift 2 ;;
    --fib-max-sec) FIB_MAX_SEC=$2; shift 2 ;;
    --fib-proto) FIB_PROTO=$2; shift 2 ;;
    --start-clean) START_CLEAN=1; shift ;;
    --clean-between-sizes) CLEAN_BETWEEN_SIZES=1; shift ;;
    --incremental-between-sizes) CLEAN_BETWEEN_SIZES=0; shift ;;
    --require-exact-container-count) REQUIRE_EXACT_CONTAINER_COUNT=1; shift ;;
    --allow-inexact-container-count) REQUIRE_EXACT_CONTAINER_COUNT=0; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown arg: $1" >&2; usage ;;
  esac
done

[[ ${ROOT:0:1} == "/" ]] || { echo "--root must be absolute path" >&2; exit 1; }
[[ "$REPEATS" =~ ^[0-9]+$ ]] || { echo "--repeats must be integer" >&2; exit 1; }
[[ "$ACTIVE_TARGETS" =~ ^[0-9]+$ ]] || { echo "--targets must be integer" >&2; exit 1; }
[[ "$ROUTES_PER_TARGET" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ "$INJECT_JOBS" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ "$READINESS_JOBS" =~ ^[0-9]+$ ]] || { echo "--readiness-jobs must be integer" >&2; exit 1; }
[[ "$REPAIR_ATTEMPTS" =~ ^[0-9]+$ ]] || { echo "--repair-attempts must be integer" >&2; exit 1; }
[[ "$POST_REMOVE_RETRIES" =~ ^[0-9]+$ ]] || { echo "--post-remove-retries must be integer" >&2; exit 1; }
[[ "$POST_REMOVE_SLEEP" =~ ^[0-9]+$ ]] || { echo "--post-remove-sleep must be integer seconds" >&2; exit 1; }
[[ "$READINESS_STABILIZE_RETRIES" =~ ^[0-9]+$ ]] || { echo "--readiness-stabilize-retries must be integer" >&2; exit 1; }
[[ "$READINESS_STABILIZE_SLEEP" =~ ^[0-9]+$ ]] || { echo "--readiness-stabilize-sleep must be integer" >&2; exit 1; }
case "$PICK_MODE" in
  first|random) ;;
  *) echo "--pick must be first|random" >&2; exit 1 ;;
esac
case "$POST_REMOVE_MODE" in
  sample|full-range) ;;
  *) echo "--post-remove-mode must be sample|full-range" >&2; exit 1 ;;
esac
if [[ -n "$SEED" && ! "$SEED" =~ ^[0-9]+$ ]]; then
  echo "--seed must be integer" >&2
  exit 1
fi
if [[ -n "$SEED" && "$PICK_MODE" != "random" ]]; then
  echo "--seed requires --pick random" >&2
  exit 1
fi
[[ -z "$TABLE" || "$TABLE" =~ ^[0-9]+$ ]] || { echo "--table must be integer" >&2; exit 1; }
[[ -z "$INSTANCE" || "$INSTANCE" =~ ^[0-9]+$ ]] || { echo "--instance must be integer" >&2; exit 1; }
[[ "$FIB_IDLE_MS" =~ ^[0-9]+$ ]] || { echo "--fib-idle-ms must be integer" >&2; exit 1; }
[[ "$FIB_MAX_SEC" =~ ^[0-9]+$ ]] || { echo "--fib-max-sec must be integer" >&2; exit 1; }
if (( FIB_PROBE_ENABLED )); then
  command -v bpftrace >/dev/null 2>&1 || { echo "bpftrace not found; required for --fib-probe" >&2; exit 1; }
  [[ -f "$FIB_WINDOW_TMPL" ]] || { echo "fib window template not found: $FIB_WINDOW_TMPL" >&2; exit 1; }
fi

IFS=',' read -r -a SIZES <<<"$SIZE_LIST"
[[ ${#SIZES[@]} -gt 0 ]] || { echo "No sizes provided" >&2; exit 1; }

D=(docker)
[[ $(id -u) -ne 0 ]] && D=(sudo docker)

LOG=""
RUN_CSV=""
STAT_CSV=""

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"
}

container_count() {
  "${D[@]}" ps --format '{{.Names}}' \
    | awk -v re="$NAME_REGEX" '$0 ~ re {c++} END {print c+0}'
}

all_container_names() {
  "${D[@]}" ps --format '{{.Names}}' \
    | awk -v re="$NAME_REGEX" '$0 ~ re {print $0}' \
    | sort -u
}

netns_count() {
  ip netns list | wc -l | tr -d ' '
}

run_clean_and_assert() {
  local scope=$1
  bash "$DELNET_SCRIPT" >>"$LOG" 2>&1
  local containers
  local netns
  local i
  for i in $(seq 1 60); do
    containers=$(container_count)
    netns=$(netns_count)
    if [[ "$containers" == "0" && "$netns" == "0" ]]; then
      break
    fi
    if (( i == 10 || i == 20 || i == 30 || i == 40 || i == 50 )); then
      log "$scope clean_retry pass=$i containers=$containers netns=$netns"
      sudo docker ps -aq | xargs -r sudo docker rm -f >>"$LOG" 2>&1 || true
    fi
    sleep 2
  done
  log "$scope clean_verify containers=$containers netns=$netns"
  if [[ "$containers" != "0" || "$netns" != "0" ]]; then
    log "$scope clean_verify_failed containers=$containers netns=$netns"
    exit 1
  fi
}

prepare_targets() {
  local out_file=$1
  local -a args=(
    install
    --n-node "$ACTIVE_TARGETS"
    --pick "$PICK_MODE"
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --start "$START_IP"
    --nexthop "$NEXTHOP"
    --save-targets "$out_file"
    --no-exclude
    --dry-run
  )
  [[ -n "$SEED" ]] && args+=(--seed "$SEED")
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  sudo bash "$INJECT_SCRIPT" "${args[@]}" >/dev/null 2>&1
}

build_fib_proto_cond() {
  local cond="0"
  local p
  IFS=',' read -r -a _protos <<<"$FIB_PROTO"
  for p in "${_protos[@]}"; do
    p="${p// }"
    [[ -z "$p" ]] && continue
    cond="$cond || \$proto == $p"
  done
  printf '%s' "$cond"
}

start_fib_probe() {
  local out_run=$1
  local bt_file="$out_run/fib_window.bt"
  local proto_cond
  proto_cond=$(build_fib_proto_cond)
  sed \
    -e "s/{{PROTO_COND}}/${proto_cond}/g" \
    -e "s/{{IDLE_MS}}/${FIB_IDLE_MS}/g" \
    -e "s/{{MAX_SEC}}/${FIB_MAX_SEC}/g" \
    "$FIB_WINDOW_TMPL" >"$bt_file"
  sudo bpftrace -q "$bt_file" >"$out_run/fib_window.raw" 2>"$out_run/fib_window.err" &
  FIB_PROBE_PID=$!
  local i
  for i in $(seq 1 20); do
    if grep -q "READY" "$out_run/fib_window.raw" 2>/dev/null; then
      return 0
    fi
    if ! sudo kill -0 "$FIB_PROBE_PID" 2>/dev/null; then
      log "fib_probe exited prematurely, see $out_run/fib_window.err"
      FIB_PROBE_PID=""
      return 1
    fi
    sleep 1
  done
  log "fib_probe did not become READY within 20s"
  sudo kill "$FIB_PROBE_PID" 2>/dev/null || true
  wait "$FIB_PROBE_PID" 2>/dev/null || true
  FIB_PROBE_PID=""
  return 1
}

finish_fib_probe() {
  local out_run=$1
  if [[ -z "${FIB_PROBE_PID:-}" ]]; then
    return 0
  fi
  local deadline=$((SECONDS + FIB_MAX_SEC + 10))
  while sudo kill -0 "$FIB_PROBE_PID" 2>/dev/null; do
    if (( SECONDS > deadline )); then
      log "fib_probe timeout, killing"
      sudo kill "$FIB_PROBE_PID" 2>/dev/null || true
      break
    fi
    sleep 1
  done
  wait "$FIB_PROBE_PID" 2>/dev/null || true
  FIB_PROBE_PID=""
  parse_fib_probe "$out_run"
}

parse_fib_probe() {
  local out_run=$1
  local raw="$out_run/fib_window.raw"
  python3 - "$raw" "$out_run/fib_window.csv" <<'PY'
import re
import sys

raw_path, csv_path = sys.argv[1], sys.argv[2]
text = open(raw_path, encoding="utf-8", errors="replace").read()

def parse_routes_window(raw: str):
    m = re.search(r"FINAL\s+routes=(\d+)\s+window_ms=(\d+)", raw)
    if m:
        return int(m.group(1)), int(m.group(2))
    m = re.search(r"FINAL\s+window_ms=(\d+)", raw)
    c = re.search(r"@count(?:\[[^\]]+\])?:\s*(\d+)", raw)
    if m and c:
        return int(c.group(1)), int(m.group(1))
    return None

parsed = parse_routes_window(text)
if parsed:
    routes, window_ms = parsed
    window_s = window_ms / 1000.0
    rps = routes / window_s if window_s > 0 else 0
    with open(csv_path, "w") as f:
        f.write("fib_routes,fib_window_ms,fib_window_s,fib_rps\n")
        f.write(f"{routes},{window_ms},{window_s:.6f},{rps:.2f}\n")
else:
    with open(csv_path, "w") as f:
        f.write("fib_routes,fib_window_ms,fib_window_s,fib_rps\n")
        f.write("0,0,0.000000,0.00\n")
    print(f"WARNING: no FINAL line in {raw_path}", file=sys.stderr)
PY
}

run_install() {
  local out_run=$1
  local targets_file="$out_run/install.targets"
  local state_file="$out_run/sharp.state"
  local -a args=(
    install
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --start "$START_IP"
    --nexthop "$NEXTHOP"
    --state-file "$state_file"
    --no-exclude
  )
  if [[ -f "${PREPARED_TARGETS_FILE:-}" ]]; then
    args+=(--targets-file "$PREPARED_TARGETS_FILE")
    cp "$PREPARED_TARGETS_FILE" "$targets_file"
  else
    args+=(--n-node "$ACTIVE_TARGETS" --pick "$PICK_MODE" --save-targets "$targets_file")
  fi
  [[ -n "$SEED" ]] && args+=(--seed "$SEED")
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  sudo bash "$INJECT_SCRIPT" "${args[@]}" >"$out_run/install.csv" 2>"$out_run/install.stderr"
}

run_remove() {
  local out_run=$1
  local targets_file="$out_run/install.targets"
  local -a args=(
    remove
    --targets-file "$targets_file"
    --start "$START_IP"
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --no-exclude
  )
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  sudo bash "$INJECT_SCRIPT" "${args[@]}" >"$out_run/remove.csv" 2>"$out_run/remove.stderr"
}

sample_prefixes() {
  python3 - "$START_IP" "$ROUTES_PER_TARGET" <<'PY'
import ipaddress
import sys

start = int(ipaddress.IPv4Address(sys.argv[1]))
count = int(sys.argv[2])
indexes = sorted(set([0, max(0, count // 2), max(0, count - 1)]))
for idx in indexes:
    print(str(ipaddress.IPv4Address(start + idx)))
PY
}

verify_post_remove() {
  local out_run=$1
  local targets_file="$out_run/install.targets"
  local verify_csv="$out_run/post_remove.csv"
  local verify_txt="$out_run/post_remove.txt"
  local attempt=1

  while (( attempt <= POST_REMOVE_RETRIES )); do
    local bad=0
    local checked=0
    local matched_total=0

    if [[ "$POST_REMOVE_MODE" == "sample" ]]; then
      local prefixes=()
      mapfile -t prefixes < <(sample_prefixes)
      {
        echo 'name,prefix,present,output'
        while IFS= read -r name; do
          [[ -z ${name// } ]] && continue
          for prefix in "${prefixes[@]}"; do
            local raw=""
            local route_cmd=""
            if [[ -n "$TABLE" ]]; then
              route_cmd="ip -4 route show table $TABLE ${prefix}/32 2>/dev/null || true"
            else
              route_cmd="ip -4 route show ${prefix}/32 2>/dev/null || true"
            fi
            if [[ ${#D[@]} -eq 2 ]]; then
              raw=$("${D[0]}" "${D[1]}" exec "$name" sh -lc "$route_cmd")
            else
              raw=$("${D[0]}" exec "$name" sh -lc "$route_cmd")
            fi
            raw=$(printf '%s' "$raw" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')
            checked=$((checked + 1))
            local present=0
            [[ -n ${raw// } ]] && present=1
            [[ $present -eq 1 ]] && bad=$((bad + 1))
            raw=${raw//\"/\"\"}
            printf '%s,%s,%s,"%s"\n' "$name" "$prefix" "$present" "$raw"
          done
        done <"$targets_file"
      } >"$verify_csv"
    else
      {
        echo 'name,matched_count,examples'
        while IFS= read -r name; do
          [[ -z ${name// } ]] && continue
          local raw=""
          local route_cmd=""
          local result=""
          local matched=0
          local examples=""
          if [[ -n "$TABLE" ]]; then
            route_cmd="ip -4 route show table $TABLE 2>/dev/null || true"
          else
            route_cmd="ip -4 route show 2>/dev/null || true"
          fi
          if [[ ${#D[@]} -eq 2 ]]; then
            raw=$("${D[0]}" "${D[1]}" exec "$name" sh -lc "$route_cmd")
          else
            raw=$("${D[0]}" exec "$name" sh -lc "$route_cmd")
          fi
          result=$(printf '%s' "$raw" | python3 - "$START_IP" "$ROUTES_PER_TARGET" <<'PY'
import ipaddress
import re
import sys

start = int(ipaddress.IPv4Address(sys.argv[1]))
count = int(sys.argv[2])
end = start + count - 1
matched = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    m = re.match(r'^(\d+\.\d+\.\d+\.\d+)(?:/(\d+))?\b', line)
    if not m:
        continue
    prefix = m.group(1)
    plen = int(m.group(2) or "32")
    if plen != 32:
        continue
    value = int(ipaddress.IPv4Address(prefix))
    if start <= value <= end:
        matched.append(prefix)
examples = " ".join(matched[:5])
print(f"{len(matched)}|{examples}")
PY
)
          matched=${result%%|*}
          examples=${result#*|}
          [[ "$matched" =~ ^[0-9]+$ ]] || matched=0
          checked=$((checked + 1))
          matched_total=$((matched_total + matched))
          if (( matched > 0 )); then
            bad=$((bad + 1))
          fi
          examples=${examples//\"/\"\"}
          printf '%s,%s,"%s"\n' "$name" "$matched" "$examples"
        done <"$targets_file"
      } >"$verify_csv"
    fi

    {
      echo "targets_file=$targets_file"
      echo "attempt=$attempt"
      echo "mode=$POST_REMOVE_MODE"
      echo "checked=$checked"
      echo "bad=$bad"
      echo "matched_total=$matched_total"
      if [[ "$POST_REMOVE_MODE" == "sample" ]]; then
        local prefixes=()
        mapfile -t prefixes < <(sample_prefixes)
        echo "prefixes=$(printf '%s ' "${prefixes[@]}" | sed 's/ $//')"
      fi
    } >"$verify_txt"

    if [[ $bad -eq 0 ]]; then
      return 0
    fi
    if (( attempt < POST_REMOVE_RETRIES )); then
      sleep "$POST_REMOVE_SLEEP"
    fi
    attempt=$((attempt + 1))
  done

  return 1
}

verify_global_prefix_absent() {
  local verify_csv=$1
  local verify_txt=$2
  local checked=0
  local bad=0
  local matched_total=0

  {
    echo 'name,matched_count,examples'
    while IFS= read -r name; do
      [[ -z ${name// } ]] && continue
      local raw=""
      local route_cmd=""
      local result=""
      local matched=0
      local examples=""
      if [[ -n "$TABLE" ]]; then
        route_cmd="ip -4 route show table $TABLE 2>/dev/null || true"
      else
        route_cmd="ip -4 route show 2>/dev/null || true"
      fi
      if [[ ${#D[@]} -eq 2 ]]; then
        raw=$("${D[0]}" "${D[1]}" exec "$name" sh -lc "$route_cmd")
      else
        raw=$("${D[0]}" exec "$name" sh -lc "$route_cmd")
      fi
      result=$(printf '%s' "$raw" | python3 - "$START_IP" "$ROUTES_PER_TARGET" <<'PY'
import ipaddress
import re
import sys

start = int(ipaddress.IPv4Address(sys.argv[1]))
count = int(sys.argv[2])
end = start + count - 1
matched = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    m = re.match(r'^(\d+\.\d+\.\d+\.\d+)(?:/(\d+))?\b', line)
    if not m:
        continue
    prefix = m.group(1)
    plen = int(m.group(2) or "32")
    if plen != 32:
        continue
    value = int(ipaddress.IPv4Address(prefix))
    if start <= value <= end:
        matched.append(prefix)
examples = " ".join(matched[:5])
print(f"{len(matched)}|{examples}")
PY
)
      matched=${result%%|*}
      examples=${result#*|}
      [[ "$matched" =~ ^[0-9]+$ ]] || matched=0
      checked=$((checked + 1))
      matched_total=$((matched_total + matched))
      if (( matched > 0 )); then
        bad=$((bad + 1))
      fi
      examples=${examples//\"/\"\"}
      printf '%s,%s,"%s"\n' "$name" "$matched" "$examples"
    done < <(all_container_names)
  } >"$verify_csv"

  {
    echo "scope=global"
    echo "checked=$checked"
    echo "bad=$bad"
    echo "matched_total=$matched_total"
  } >"$verify_txt"

  [[ $bad -eq 0 ]]
}

wait_for_global_prefix_absent() {
  local verify_csv=$1
  local verify_txt=$2
  local timeout_sec=$3
  local deadline=$((SECONDS + timeout_sec))
  while (( SECONDS <= deadline )); do
    if verify_global_prefix_absent "$verify_csv" "$verify_txt"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

append_run() {
  python3 - "$1" "$2" "$3" "$4" "$5" "$RUN_CSV" "$ROUTES_PER_TARGET" <<'PY'
import csv
import pathlib
import re
import statistics
import sys

size, run, gate_ok, repair_count, out_dir, run_csv, routes_per_target = sys.argv[1:8]
out = pathlib.Path(out_dir)
rows = list(csv.DictReader((out / "install.csv").open()))
cmd = [int(r["cmd_ms"]) for r in rows if r.get("cmd_ms") and r["cmd_ms"].isdigit()]
ok = sum(1 for r in rows if r.get("rc") == "0")
wall = re.search(r"wall_s,([0-9.]+)", (out / "install.time").read_text()).group(1)
wall_f = float(wall)
routes_total = ok * int(routes_per_target)
remove_rows = list(csv.DictReader((out / "remove.csv").open())) if (out / "remove.csv").exists() else []
remove_ok = sum(1 for r in remove_rows if r.get("rc") == "0")
verify_bad = 0
verify_checked = 0
verify_ok = ""
verify_txt = out / "post_remove.txt"
if verify_txt.exists():
    data = {}
    for line in verify_txt.read_text().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            data[k] = v
    verify_bad = int(data.get("bad", "0"))
    verify_checked = int(data.get("checked", "0"))
    verify_ok = "1" if verify_bad == 0 else "0"

fib_routes = ""
fib_window_ms = ""
fib_window_s = ""
fib_rps = ""
fib_csv = out / "fib_window.csv"
if fib_csv.exists():
    fib_rows = list(csv.DictReader(fib_csv.open()))
    if fib_rows:
        fr = fib_rows[0]
        fib_routes = fr.get("fib_routes", "")
        fib_window_ms = fr.get("fib_window_ms", "")
        fib_window_s = fr.get("fib_window_s", "")
        fib_rps = fr.get("fib_rps", "")

fieldnames = [
    "size", "run", "gate_ok", "repair_count", "targets", "ok_targets", "routes",
    "wall_s", "wall_rps", "cmd_ms_avg", "cmd_ms_p95", "cmd_ms_max",
    "fib_routes", "fib_window_ms", "fib_window_s", "fib_rps",
    "remove_targets", "remove_ok_targets", "post_remove_checked", "post_remove_bad",
    "post_remove_ok", "out_dir"
]
with open(run_csv, "a", newline="", encoding="utf-8") as fh:
    w = csv.DictWriter(fh, fieldnames=fieldnames)
    w.writerow({
        "size": size,
        "run": run,
        "gate_ok": gate_ok,
        "repair_count": repair_count,
        "targets": len(rows),
        "ok_targets": ok,
        "routes": routes_total,
        "wall_s": f"{wall_f:.6f}",
        "wall_rps": f"{routes_total / wall_f:.2f}",
        "cmd_ms_avg": f"{statistics.mean(cmd):.2f}" if cmd else "",
        "cmd_ms_p95": f"{statistics.quantiles(cmd, n=20, method='inclusive')[18]:.2f}" if len(cmd) >= 2 else (f"{cmd[0]:.2f}" if cmd else ""),
        "cmd_ms_max": max(cmd) if cmd else "",
        "fib_routes": fib_routes,
        "fib_window_ms": fib_window_ms,
        "fib_window_s": fib_window_s,
        "fib_rps": fib_rps,
        "remove_targets": len(remove_rows),
        "remove_ok_targets": remove_ok,
        "post_remove_checked": verify_checked,
        "post_remove_bad": verify_bad,
        "post_remove_ok": verify_ok,
        "out_dir": out_dir,
    })
PY
}

append_stats() {
  python3 - "$1" "$2" "$3" "$4" "$REPEATS" "$RUN_CSV" "$STAT_CSV" <<'PY'
import csv
import statistics
import sys

size, build_mode, build_seconds, container_count, repeats, run_csv, stat_csv = sys.argv[1:8]
rows = [r for r in csv.DictReader(open(run_csv, newline="", encoding="utf-8")) if r["size"] == size]
wall_rps = [float(r["wall_rps"]) for r in rows]
wall_s = [float(r["wall_s"]) for r in rows]
cmd_avg = [float(r["cmd_ms_avg"]) for r in rows if r["cmd_ms_avg"]]
fib_rps_vals = [float(r["fib_rps"]) for r in rows if r.get("fib_rps") and float(r["fib_rps"]) > 0]
fib_window_s_vals = [float(r["fib_window_s"]) for r in rows if r.get("fib_window_s") and float(r["fib_window_s"]) > 0]
post_remove_fail_runs = sum(1 for r in rows if r["post_remove_ok"] == "0")
mn = min(wall_rps)
mx = max(wall_rps)
fieldnames = [
    "size", "build_mode", "build_seconds", "container_count", "repeats",
    "avg_wall_rps", "min_wall_rps", "max_wall_rps", "spread_rps", "ratio_max_min",
    "avg_wall_s", "avg_cmd_ms_avg",
    "avg_fib_rps", "min_fib_rps", "max_fib_rps", "avg_fib_window_s",
    "post_remove_fail_runs"
]
with open(stat_csv, "a", newline="", encoding="utf-8") as fh:
    w = csv.DictWriter(fh, fieldnames=fieldnames)
    w.writerow({
        "size": size,
        "build_mode": build_mode,
        "build_seconds": build_seconds,
        "container_count": container_count,
        "repeats": repeats,
        "avg_wall_rps": f"{statistics.mean(wall_rps):.2f}",
        "min_wall_rps": f"{mn:.2f}",
        "max_wall_rps": f"{mx:.2f}",
        "spread_rps": f"{(mx - mn):.2f}",
        "ratio_max_min": f"{(mx / mn):.4f}" if mn > 0 else "",
        "avg_wall_s": f"{statistics.mean(wall_s):.6f}",
        "avg_cmd_ms_avg": f"{statistics.mean(cmd_avg):.2f}" if cmd_avg else "",
        "avg_fib_rps": f"{statistics.mean(fib_rps_vals):.2f}" if fib_rps_vals else "",
        "min_fib_rps": f"{min(fib_rps_vals):.2f}" if fib_rps_vals else "",
        "max_fib_rps": f"{max(fib_rps_vals):.2f}" if fib_rps_vals else "",
        "avg_fib_window_s": f"{statistics.mean(fib_window_s_vals):.6f}" if fib_window_s_vals else "",
        "post_remove_fail_runs": post_remove_fail_runs,
    })
PY
}

ready_with_repair() {
  local out_run=$1
  local result_file="$out_run/readiness_result.txt"
  local attempt stable_try bad_count repair_count=0

  run_ready_check() {
    sudo bash "$READY_SCRIPT" --name-regex "$NAME_REGEX" --jobs "$READINESS_JOBS" --out-csv "$out_run/readiness.csv" >"$out_run/readiness.txt" 2>/dev/null
  }

  stabilize_ready_check() {
    local phase=$1
    for stable_try in $(seq 1 "$READINESS_STABILIZE_RETRIES"); do
      if run_ready_check; then
        return 0
      fi
      bad_count=$(awk -F= '/^bad=/{print $2}' "$out_run/readiness.txt" | tail -n1)
      [[ -n "$bad_count" ]] || bad_count=0
      log "readiness_stabilize phase=$phase try=$stable_try bad=$bad_count"
      sleep "$READINESS_STABILIZE_SLEEP"
    done
    return 1
  }

  if stabilize_ready_check initial; then
    echo "1,$repair_count" >"$result_file"
    return 0
  fi

  for attempt in $(seq 1 "$REPAIR_ATTEMPTS"); do
    bad_count=$(awk -F= '/^bad=/{print $2}' "$out_run/readiness.txt" | tail -n1)
    [[ -n "$bad_count" ]] || bad_count=0
    if [[ "$bad_count" == "0" ]]; then
      echo "1,$repair_count" >"$result_file"
      return 0
    fi
    awk -F, 'NR>1 && $2==0 {print $1}' "$out_run/readiness.csv" >"$out_run/bad.targets"
    log "repair attempt=$attempt bad_count=$bad_count targets=$(tr '\n' ' ' < "$out_run/bad.targets" | sed 's/ $//')"
    sudo bash "$REPAIR_SCRIPT" start --targets-file "$out_run/bad.targets" --jobs 16 --only frr >"$out_run/repair_${attempt}.csv" 2>"$out_run/repair_${attempt}.stderr" || true
    repair_count=$((repair_count + 1))
    if stabilize_ready_check "repair_$attempt"; then
      echo "1,$repair_count" >"$result_file"
      return 0
    fi
  done

  echo "0,$repair_count" >"$result_file"
  return 1
}

mkdir -p "$ROOT"
LOG="$ROOT/progress.log"
RUN_CSV="$ROOT/runs.csv"
STAT_CSV="$ROOT/stats.csv"

printf 'size,run,gate_ok,repair_count,targets,ok_targets,routes,wall_s,wall_rps,cmd_ms_avg,cmd_ms_p95,cmd_ms_max,fib_routes,fib_window_ms,fib_window_s,fib_rps,remove_targets,remove_ok_targets,post_remove_checked,post_remove_bad,post_remove_ok,out_dir\n' >"$RUN_CSV"
printf 'size,build_mode,build_seconds,container_count,repeats,avg_wall_rps,min_wall_rps,max_wall_rps,spread_rps,ratio_max_min,avg_wall_s,avg_cmd_ms_avg,avg_fib_rps,min_fib_rps,max_fib_rps,avg_fib_window_s,post_remove_fail_runs\n' >"$STAT_CSV"

if (( START_CLEAN )) && (( ! CLEAN_BETWEEN_SIZES )); then
  log "start-clean begin"
  run_clean_and_assert "start-clean"
  log "start-clean done"
fi

prev=0
for size in "${SIZES[@]}"; do
  out_size="$ROOT/s${size}"
  mkdir -p "$out_size"
  if (( CLEAN_BETWEEN_SIZES )); then
    log "size=$size clean_between_sizes begin"
    run_clean_and_assert "size=$size"
    log "size=$size clean_between_sizes done"
  fi
  if (( prev == 0 || CLEAN_BETWEEN_SIZES )); then
    build_mode="fresh"
  else
    build_mode="incremental"
  fi
  log "size=$size build_mode=$build_mode start"
  build_start=$(date +%s)
  bash "$BUILD_SCRIPT" 1 "$size" 0 >>"$LOG" 2>&1
  build_end=$(date +%s)
  build_seconds=$((build_end - build_start))
  built_containers=$(container_count)
  log "size=$size build_done build_seconds=$build_seconds containers=$built_containers"
  if (( REQUIRE_EXACT_CONTAINER_COUNT )) && [[ "$built_containers" != "$size" ]]; then
    log "size=$size build_count_mismatch expected=$size actual=$built_containers"
    exit 1
  fi

  PREPARED_TARGETS_FILE="$out_size/prepared.targets"
  prepare_targets "$PREPARED_TARGETS_FILE"
  log "size=$size targets prepared -> $PREPARED_TARGETS_FILE"

  for run in $(seq 1 "$REPEATS"); do
    out_run="$out_size/run${run}"
    mkdir -p "$out_run"
    log "size=$size run=$run readiness start"
    ready_with_repair "$out_run" || true
    gate_info=$(cat "$out_run/readiness_result.txt")
    gate_ok=${gate_info%,*}
    repair_count=${gate_info#*,}
    log "size=$size run=$run readiness gate_ok=$gate_ok repair_count=$repair_count"
    [[ "$gate_ok" == "1" ]] || { log "size=$size run=$run readiness failed after repair"; exit 1; }

    if ! verify_global_prefix_absent "$out_run/global_before.csv" "$out_run/global_before.txt"; then
      global_bad_before=$(awk -F= '/^bad=/{print $2}' "$out_run/global_before.txt" | tail -n1)
      global_matched_before=$(awk -F= '/^matched_total=/{print $2}' "$out_run/global_before.txt" | tail -n1)
      log "size=$size run=$run global baseline polluted bad=${global_bad_before:-unknown} matched_total=${global_matched_before:-unknown}"
      exit 1
    fi

    if (( FIB_PROBE_ENABLED )); then
      if ! start_fib_probe "$out_run"; then
        log "size=$size run=$run fib_probe start failed, falling back to wall time only"
      fi
    fi

    start_ns=$(date +%s%N)
    run_install "$out_run"
    end_ns=$(date +%s%N)
    python3 - <<PY >"$out_run/install.time"
start_ns = int("$start_ns")
end_ns = int("$end_ns")
print(f"wall_s,{(end_ns - start_ns)/1e9:.6f}")
PY

    if (( FIB_PROBE_ENABLED )) && [[ -n "${FIB_PROBE_PID:-}" ]]; then
      finish_fib_probe "$out_run"
      log "size=$size run=$run fib_probe done"
    fi

    run_remove "$out_run"
    if verify_post_remove "$out_run"; then
      log "size=$size run=$run post_remove_ok=1"
    else
      log "size=$size run=$run post_remove_ok=0"
      append_run "$size" "$run" "$gate_ok" "$repair_count" "$out_run"
      exit 1
    fi

    if ! wait_for_global_prefix_absent "$out_run/global_after_remove.csv" "$out_run/global_after_remove.txt" $((POST_REMOVE_RETRIES * POST_REMOVE_SLEEP + 1)); then
      global_bad_after=$(awk -F= '/^bad=/{print $2}' "$out_run/global_after_remove.txt" | tail -n1)
      global_matched_after=$(awk -F= '/^matched_total=/{print $2}' "$out_run/global_after_remove.txt" | tail -n1)
      log "size=$size run=$run global_post_remove_ok=0 bad=${global_bad_after:-unknown} matched_total=${global_matched_after:-unknown}"
      append_run "$size" "$run" "$gate_ok" "$repair_count" "$out_run"
      exit 1
    fi
    log "size=$size run=$run global_post_remove_ok=1"

    append_run "$size" "$run" "$gate_ok" "$repair_count" "$out_run"
    log "size=$size run=$run complete"
  done

  append_stats "$size" "$build_mode" "$build_seconds" "$built_containers"
  log "size=$size stats appended"
  prev=$size
done

log "ROOT=$ROOT"
log "STAT_CSV=$STAT_CSV"
cat "$STAT_CSV"
