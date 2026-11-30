#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  run_sharpd_fpm_null_sweep.sh [options]

Options:
  --root PATH              Output directory root (default: /tmp/sharpd_fpm_null_sweep_<ts>)
  --sizes LIST             Comma-separated container counts (default: 1,10,50,100,200,400,800,1200,1584)
  --repeats N              Repeats per size (default: 3)
  --targets N              Active containers per run (default: 10, auto-clamped by size)
  --count N                Routes per active container (default: 5000)
  --jobs N                 Parallel vtysh workers (default: 16)
  --image NAME             FRR image (default: frr-ospf-nflood-nage-nkrnl:sharpd)
  --server-bin PATH        C FPM sink server binary (default: <repo>/bin/fpm-null-server)
  --port N                 FPM TCP port on host (default: 2620)
  --start-ip A.B.C.D       First sharpd prefix (default: 20.0.0.0)
  --nexthop A.B.C.D|auto   sharpd nexthop (default: auto)
  --pick MODE              Target selection mode: first|random (default: first)
  --seed N                 Random seed when --pick random
  --table N                Optional zebra table id
  --instance N             Optional zapi instance id
  --name-regex REGEX       Container name regex (default: ^S[0-9]+_[0-9]+$)
  --readiness-jobs N       Parallel readiness jobs (default: 32)
  --fpm-enable-parallel N  Parallelism for enable_frr_FPM.sh (default: 16)
  --fpm-settle-sec N       Wait after enabling FPM (default: 5)
  --server-read-buf BYTES  Null server read buffer (default: 262144)
  --server-settle-sec N    Wait after server ready/restart for FPM reconnect (default: 5)
  --post-install-settle-sec N  Wait after sharp install before stopping server (default: 5)
  --remove-settle-sec N    Wait after sharp remove (default: 2)
  --start-clean            Clean once before the sweep
  --clean-between-sizes    Clean before each size (default)
  --incremental-between-sizes  Reuse previous live topology between sizes
  --skip-build             Reuse existing C binary without make
  -h, --help               Show this help

Outputs:
  - runs.csv: per-run install throughput
  - stats.csv: per-size aggregate summary
  - progress.log: build / readiness / install progress
  - s<size>/baseline/: baseline FPM sync capture for reconnect noise subtraction
  - s<size>/run<k>/: install/remove raw artifacts
EOF
  exit 1
}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

BUILD_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/build_constellation_parallel_netonly.sh"
READY_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/check_frr_readiness.sh"
INJECT_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/sharp_inject_routes.sh"
DELNET_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/delNet.sh"
ENABLE_FPM_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/enable_frr_FPM.sh"
REPAIR_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/stop_frr.sh"

ROOT="/tmp/sharpd_fpm_null_sweep_$(date +%Y%m%d_%H%M%S)"
SIZE_LIST="1,10,50,100,200,400,800,1200,1584"
REPEATS=3
ACTIVE_TARGETS=10
ROUTES_PER_TARGET=5000
INJECT_JOBS=16
IMAGE="frr-ospf-nflood-nage-nkrnl:sharpd"
SERVER_BIN="$REPO_ROOT/bin/fpm-null-server"
PORT=2620
START_IP="20.0.0.0"
NEXTHOP="auto"
PICK_MODE="first"
SEED=""
TABLE=""
INSTANCE=""
NAME_REGEX='^S[0-9]+_[0-9]+$'
READINESS_JOBS=32
REPAIR_ATTEMPTS=3
READINESS_STABILIZE_RETRIES=3
READINESS_STABILIZE_SLEEP=2
FPM_ENABLE_PARALLEL=16
FPM_SETTLE_SEC=5
SERVER_READ_BUF=262144
SERVER_SETTLE_SEC=5
POST_INSTALL_SETTLE_SEC=5
REMOVE_SETTLE_SEC=2
START_CLEAN=0
CLEAN_BETWEEN_SIZES=1
BUILD_BINS=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --sizes) SIZE_LIST=$2; shift 2 ;;
    --repeats) REPEATS=$2; shift 2 ;;
    --targets) ACTIVE_TARGETS=$2; shift 2 ;;
    --count) ROUTES_PER_TARGET=$2; shift 2 ;;
    --jobs) INJECT_JOBS=$2; shift 2 ;;
    --image) IMAGE=$2; shift 2 ;;
    --server-bin) SERVER_BIN=$2; shift 2 ;;
    --port) PORT=$2; shift 2 ;;
    --start-ip) START_IP=$2; shift 2 ;;
    --nexthop) NEXTHOP=$2; shift 2 ;;
    --pick) PICK_MODE=$2; shift 2 ;;
    --seed) SEED=$2; shift 2 ;;
    --table) TABLE=$2; shift 2 ;;
    --instance) INSTANCE=$2; shift 2 ;;
    --name-regex) NAME_REGEX=$2; shift 2 ;;
    --readiness-jobs) READINESS_JOBS=$2; shift 2 ;;
    --fpm-enable-parallel) FPM_ENABLE_PARALLEL=$2; shift 2 ;;
    --fpm-settle-sec) FPM_SETTLE_SEC=$2; shift 2 ;;
    --server-read-buf) SERVER_READ_BUF=$2; shift 2 ;;
    --server-settle-sec) SERVER_SETTLE_SEC=$2; shift 2 ;;
    --post-install-settle-sec) POST_INSTALL_SETTLE_SEC=$2; shift 2 ;;
    --remove-settle-sec) REMOVE_SETTLE_SEC=$2; shift 2 ;;
    --start-clean) START_CLEAN=1; shift ;;
    --clean-between-sizes) CLEAN_BETWEEN_SIZES=1; shift ;;
    --incremental-between-sizes) CLEAN_BETWEEN_SIZES=0; shift ;;
    --skip-build) BUILD_BINS=0; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown arg: $1" >&2; usage ;;
  esac
done

[[ $(id -u) -eq 0 ]] || { echo "Please run as root (sudo)." >&2; exit 1; }
[[ ${ROOT:0:1} == "/" ]] || { echo "--root must be absolute path" >&2; exit 1; }
[[ ${SERVER_BIN:0:1} == "/" ]] || { echo "--server-bin must be absolute path" >&2; exit 1; }
[[ "$REPEATS" =~ ^[0-9]+$ ]] || { echo "--repeats must be integer" >&2; exit 1; }
[[ "$ACTIVE_TARGETS" =~ ^[0-9]+$ ]] || { echo "--targets must be integer" >&2; exit 1; }
[[ "$ROUTES_PER_TARGET" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ "$INJECT_JOBS" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "--port must be integer" >&2; exit 1; }
[[ "$READINESS_JOBS" =~ ^[0-9]+$ ]] || { echo "--readiness-jobs must be integer" >&2; exit 1; }
[[ "$FPM_ENABLE_PARALLEL" =~ ^[0-9]+$ ]] || { echo "--fpm-enable-parallel must be integer" >&2; exit 1; }
[[ "$FPM_SETTLE_SEC" =~ ^[0-9]+$ ]] || { echo "--fpm-settle-sec must be integer" >&2; exit 1; }
[[ "$SERVER_READ_BUF" =~ ^[0-9]+$ ]] || { echo "--server-read-buf must be integer" >&2; exit 1; }
[[ "$SERVER_SETTLE_SEC" =~ ^[0-9]+$ ]] || { echo "--server-settle-sec must be integer" >&2; exit 1; }
[[ "$POST_INSTALL_SETTLE_SEC" =~ ^[0-9]+$ ]] || { echo "--post-install-settle-sec must be integer" >&2; exit 1; }
[[ "$REMOVE_SETTLE_SEC" =~ ^[0-9]+$ ]] || { echo "--remove-settle-sec must be integer" >&2; exit 1; }
case "$PICK_MODE" in
  first|random) ;;
  *) echo "--pick must be first|random" >&2; exit 1 ;;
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

mkdir -p "$ROOT"
LOG="$ROOT/progress.log"
RUN_CSV="$ROOT/runs.csv"
STAT_CSV="$ROOT/stats.csv"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"
}

if (( BUILD_BINS )); then
  make -C "$REPO_ROOT/tools/fpm_null_server" build >/dev/null
fi
[[ -x "$SERVER_BIN" ]] || { echo "server binary not found: $SERVER_BIN" >&2; exit 1; }

printf '%s\n' 'size,run,targets,routes_per_target,routes_requested,install_wall_s,install_ok_targets,baseline_messages,baseline_bytes,server_messages_total,server_messages_effective,server_message_window_s,server_message_rps,server_bytes_per_s,status' >"$RUN_CSV"

server_pid=""
cleanup() {
  if [[ -n "${server_pid:-}" ]]; then
    kill -INT "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
}
trap cleanup EXIT

wait_for_ready() {
  local path=$1
  local deadline=$((SECONDS + 30))
  while (( SECONDS < deadline )); do
    if [[ -f "$path" ]]; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

container_count() {
  docker ps --format '{{.Names}}' | awk -v re="$NAME_REGEX" '$0 ~ re {c++} END {print c+0}'
}

run_clean() {
  log "clean sharpd environment"
  bash "$DELNET_SCRIPT" >>"$LOG" 2>&1 || true
}

ready_with_repair() {
  local out_dir=$1
  local result_file="$out_dir/readiness_result.txt"
  local attempt stable_try bad_count repair_count=0

  run_ready_check() {
    bash "$READY_SCRIPT" --jobs "$READINESS_JOBS" --name-regex "$NAME_REGEX" --out-csv "$out_dir/readiness.csv" >"$out_dir/readiness.txt" 2>/dev/null
  }

  stabilize_ready_check() {
    local phase=$1
    for stable_try in $(seq 1 "$READINESS_STABILIZE_RETRIES"); do
      if run_ready_check; then
        return 0
      fi
      bad_count=$(awk -F= '/^bad=/{print $2}' "$out_dir/readiness.txt" | tail -n1)
      [[ -n "$bad_count" ]] || bad_count=0
      log "readiness_stabilize size_dir=$(basename "$out_dir") phase=$phase try=$stable_try bad=$bad_count"
      sleep "$READINESS_STABILIZE_SLEEP"
    done
    return 1
  }

  if stabilize_ready_check initial; then
    echo "1,$repair_count" >"$result_file"
    return 0
  fi

  for attempt in $(seq 1 "$REPAIR_ATTEMPTS"); do
    bad_count=$(awk -F= '/^bad=/{print $2}' "$out_dir/readiness.txt" | tail -n1)
    [[ -n "$bad_count" ]] || bad_count=0
    if [[ "$bad_count" == "0" ]]; then
      echo "1,$repair_count" >"$result_file"
      return 0
    fi
    awk -F, 'NR>1 && $2==0 {print $1}' "$out_dir/readiness.csv" >"$out_dir/bad.targets"
    log "repair attempt=$attempt bad_count=$bad_count targets=$(tr '\n' ' ' < "$out_dir/bad.targets" | sed 's/ $//')"
    bash "$REPAIR_SCRIPT" start --targets-file "$out_dir/bad.targets" --jobs 16 --only frr >"$out_dir/repair_${attempt}.csv" 2>"$out_dir/repair_${attempt}.stderr" || true
    repair_count=$((repair_count + 1))
    if stabilize_ready_check "repair_$attempt"; then
      echo "1,$repair_count" >"$result_file"
      return 0
    fi
  done

  echo "0,$repair_count" >"$result_file"
  return 1
}

trigger_fpm_reconnect() {
  local out_log=$1
  FPM_PORT="$PORT" MAX_PARALLEL="$FPM_ENABLE_PARALLEL" CONTAINER_PREFIX='^S' MGMT_NET_PREFIX='frr-mgmt' \
    bash "$ENABLE_FPM_SCRIPT" >"$out_log" 2>&1
  sleep "$FPM_SETTLE_SEC"
}

start_server() {
  local out_dir=$1
  local ready_file="$out_dir/server.ready"
  rm -f "$ready_file"
  "$SERVER_BIN" \
    --host 0.0.0.0 \
    --port "$PORT" \
    --backlog 8192 \
    --read-buf "$SERVER_READ_BUF" \
    --ready-file "$ready_file" \
    >"$out_dir/server.json" 2>"$out_dir/server.stderr" &
  server_pid=$!
  if ! wait_for_ready "$ready_file"; then
    log "server did not become ready in $out_dir"
    exit 1
  fi
  sleep "$SERVER_SETTLE_SEC"
}

stop_server() {
  if [[ -z "${server_pid:-}" ]]; then
    return 0
  fi
  kill -INT "$server_pid" 2>/dev/null || true
  wait "$server_pid"
  server_pid=""
}

prepare_targets() {
  local size=$1
  local out_file=$2
  local effective_targets=$3
  local -a args=(
    install
    --n-node "$effective_targets"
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
  log "prepare targets size=$size effective_targets=$effective_targets"
  bash "$INJECT_SCRIPT" "${args[@]}" >"$out_file.preview" 2>"$out_file.stderr"
}

run_install() {
  local out_dir=$1
  local targets_file=$2
  local start_ns
  local end_ns
  start_ns=$(date +%s%N)
  local -a args=(
    install
    --targets-file "$targets_file"
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --start "$START_IP"
    --nexthop "$NEXTHOP"
    --no-exclude
  )
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  bash "$INJECT_SCRIPT" "${args[@]}" >"$out_dir/install.csv" 2>"$out_dir/install.stderr"
  end_ns=$(date +%s%N)
  python3 - "$start_ns" "$end_ns" >"$out_dir/install.time" <<'PY'
import sys
start_ns = int(sys.argv[1])
end_ns = int(sys.argv[2])
print(f"wall_s,{(end_ns - start_ns) / 1e9:.9f}")
PY
}

run_remove() {
  local out_dir=$1
  local targets_file=$2
  local -a args=(
    remove
    --targets-file "$targets_file"
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --start "$START_IP"
    --no-exclude
  )
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  bash "$INJECT_SCRIPT" "${args[@]}" >"$out_dir/remove.csv" 2>"$out_dir/remove.stderr"
}

append_run() {
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$RUN_CSV" <<'PY'
import csv
import json
import pathlib
import re
import sys

run_dir = pathlib.Path(sys.argv[1])
size = sys.argv[2]
run_id = sys.argv[3]
targets = int(sys.argv[4])
routes_per_target = int(sys.argv[5])
baseline_json = pathlib.Path(sys.argv[6])
run_csv = pathlib.Path(sys.argv[7])

baseline = json.loads(baseline_json.read_text())
server = json.loads((run_dir / "server.json").read_text())
install_rows = list(csv.DictReader((run_dir / "install.csv").open()))
install_ok = sum(1 for row in install_rows if row.get("rc") == "0")
routes_requested = targets * routes_per_target
wall_match = re.search(r"wall_s,([0-9.]+)", (run_dir / "install.time").read_text())
wall_s = float(wall_match.group(1)) if wall_match else 0.0

baseline_messages = int(baseline.get("complete_messages", 0))
baseline_bytes = int(baseline.get("bytes_received", 0))
server_messages_total = int(server.get("complete_messages", 0))
server_messages_effective = server_messages_total - baseline_messages
if server_messages_effective < 0:
    server_messages_effective = 0
server_message_window_s = float(server.get("message_window_s", 0.0))
server_message_rps = float(server.get("message_rps", 0.0))
server_bytes_per_s = float(server.get("bytes_per_s", 0.0))

status = "ok"
if install_ok != targets:
    status = "install_error"
elif int(server.get("invalid_headers", 0)) != 0 or int(server.get("read_errors", 0)) != 0:
    status = "server_error"
elif server_messages_effective < routes_requested:
    status = "short_rx"

row = [
    size,
    run_id,
    str(targets),
    str(routes_per_target),
    str(routes_requested),
    f"{wall_s:.9f}",
    str(install_ok),
    str(baseline_messages),
    str(baseline_bytes),
    str(server_messages_total),
    str(server_messages_effective),
    f"{server_message_window_s:.9f}",
    f"{server_message_rps:.3f}",
    f"{server_bytes_per_s:.3f}",
    status,
]
with run_csv.open("a", encoding="utf-8") as fh:
    fh.write(",".join(row) + "\n")
PY
}

summarize_stats() {
  python3 - "$RUN_CSV" "$STAT_CSV" <<'PY'
import csv
import pathlib
import statistics
import sys

run_csv = pathlib.Path(sys.argv[1])
stat_csv = pathlib.Path(sys.argv[2])
rows = list(csv.DictReader(run_csv.open()))
groups = {}
for row in rows:
    groups.setdefault(row["size"], []).append(row)

with stat_csv.open("w", encoding="utf-8") as fh:
    fh.write("size,runs,ok_runs,targets,routes_per_target,mean_install_wall_s,mean_effective_messages,mean_server_message_rps,max_server_message_rps\n")
    for size in sorted(groups, key=lambda x: int(x)):
      items = groups[size]
      ok_items = [r for r in items if r["status"] == "ok"]
      mean_install = statistics.mean(float(r["install_wall_s"]) for r in items) if items else 0.0
      mean_msgs = statistics.mean(float(r["server_messages_effective"]) for r in items) if items else 0.0
      mean_rps = statistics.mean(float(r["server_message_rps"]) for r in items) if items else 0.0
      max_rps = max(float(r["server_message_rps"]) for r in items) if items else 0.0
      fh.write(
          f"{size},{len(items)},{len(ok_items)},{items[0]['targets']},{items[0]['routes_per_target']},"
          f"{mean_install:.9f},{mean_msgs:.3f},{mean_rps:.3f},{max_rps:.3f}\n"
      )
PY
}

IFS=',' read -r -a SIZES <<<"$SIZE_LIST"
for size in "${SIZES[@]}"; do
  [[ "$size" =~ ^[0-9]+$ ]] || { echo "invalid size: $size" >&2; exit 1; }
done

if (( START_CLEAN )); then
  run_clean
fi

for size in "${SIZES[@]}"; do
  size_dir="$ROOT/s${size}"
  mkdir -p "$size_dir"
  effective_targets=$ACTIVE_TARGETS
  if (( effective_targets > size )); then
    effective_targets=$size
  fi

  if (( CLEAN_BETWEEN_SIZES )); then
    run_clean
  fi

  log "build size=$size image=$IMAGE"
  DOCKER_IMAGE="$IMAGE" bash "$BUILD_SCRIPT" "$size" 1 0 >>"$LOG" 2>&1

  live_count=$(container_count)
  log "build complete size=$size live_count=$live_count"
  if [[ "$live_count" != "$size" ]]; then
    log "container count mismatch requested=$size live=$live_count"
    exit 1
  fi

  log "check readiness size=$size"
  if ! ready_with_repair "$size_dir"; then
    log "readiness failed size=$size"
    exit 1
  fi

  log "enable FPM size=$size"
  trigger_fpm_reconnect "$size_dir/enable_fpm.log"

  targets_file="$size_dir/targets.txt"
  prepare_targets "$size" "$targets_file" "$effective_targets"

  baseline_dir="$size_dir/baseline"
  mkdir -p "$baseline_dir"
  log "baseline capture size=$size"
  start_server "$baseline_dir"
  trigger_fpm_reconnect "$baseline_dir/fpm_reconnect.log"
  stop_server

  for run_idx in $(seq 1 "$REPEATS"); do
    run_dir="$size_dir/run$(printf '%02d' "$run_idx")"
    mkdir -p "$run_dir"
    cp "$targets_file" "$run_dir/install.targets"

    log "run size=$size idx=$run_idx targets=$effective_targets routes_per_target=$ROUTES_PER_TARGET"
    start_server "$run_dir"
    trigger_fpm_reconnect "$run_dir/fpm_reconnect.log"
    run_install "$run_dir" "$run_dir/install.targets"
    sleep "$POST_INSTALL_SETTLE_SEC"
    stop_server
    append_run "$run_dir" "$size" "$run_idx" "$effective_targets" "$ROUTES_PER_TARGET" "$baseline_dir/server.json"

    run_remove "$run_dir" "$run_dir/install.targets"
    sleep "$REMOVE_SETTLE_SEC"
  done
done

summarize_stats
log "done root=$ROOT"
