#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_route_injector_listener_bpftrace_suite.sh [OUT_DIR]

默认行为:
  1. 清理 route injector / listener 相关残留 netns 和进程
  2. 跑 route injector baseline（LISTENERS=0，threads=1/2/4/8/16/32）
  3. 跑 cross-netns listener sweep（listeners=500/1000/1584/2000/2500/3000）
  4. 所有路由吞吐主口径统一使用 bpftrace fib_table_insert

可通过环境变量调整:
  INJECTOR_THREADS="1 2 4 8 16 32"
  LISTENER_COUNTS="500 1000 1584 2000 2500 3000"
  INJECTOR_COUNT=1000000
  INJECTOR_BATCH=1
  LISTENER_COUNT=1000000
  LISTENER_BATCH=64
  FIB_PROTO=static
  FIB_IDLE_MS=1000
  FIB_MAX_SEC=1800
  HEARTBEAT_SEC=60
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
RUN_SCRIPT="${ROOT_DIR}/scripts/measurements/run_netlink_cross_netns_listener_bench.sh"
OUT_DIR="${1:-/tmp/route_injector_listener_bpftrace_$(date +%Y%m%d_%H%M%S)}"

INJECTOR_THREADS="${INJECTOR_THREADS:-1 2 4 8 16 32}"
LISTENER_COUNTS="${LISTENER_COUNTS:-500 1000 1584 2000 2500 3000}"
INJECTOR_COUNT="${INJECTOR_COUNT:-1000000}"
INJECTOR_BATCH="${INJECTOR_BATCH:-1}"
LISTENER_COUNT="${LISTENER_COUNT:-1000000}"
LISTENER_BATCH="${LISTENER_BATCH:-64}"
FIB_PROTO="${FIB_PROTO:-static}"
FIB_IDLE_MS="${FIB_IDLE_MS:-1000}"
FIB_MAX_SEC="${FIB_MAX_SEC:-1800}"
HEARTBEAT_SEC="${HEARTBEAT_SEC:-60}"

LOG="${OUT_DIR}/suite.log"
HEARTBEAT_PID=""

mkdir -p "${OUT_DIR}/injector" "${OUT_DIR}/listener"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"
}

start_heartbeat() {
  (
    while true; do
      sleep "$HEARTBEAT_SEC"
      log "suite heartbeat"
    done
  ) &
  HEARTBEAT_PID=$!
}

stop_heartbeat() {
  if [[ -n "${HEARTBEAT_PID:-}" ]]; then
    kill "$HEARTBEAT_PID" >/dev/null 2>&1 || true
    wait "$HEARTBEAT_PID" 2>/dev/null || true
    HEARTBEAT_PID=""
  fi
}

cleanup_runtime_artifacts() {
  set +e
  pkill -TERM -f -- "$RUN_SCRIPT" >/dev/null 2>&1 || true
  pkill -TERM -x netlink-subscriber >/dev/null 2>&1 || true
  pkill -TERM -x netlink-injector >/dev/null 2>&1 || true
  pkill -TERM -x bpftrace >/dev/null 2>&1 || true
  sleep 1
  pkill -KILL -f -- "$RUN_SCRIPT" >/dev/null 2>&1 || true
  pkill -KILL -x netlink-subscriber >/dev/null 2>&1 || true
  pkill -KILL -x netlink-injector >/dev/null 2>&1 || true
  pkill -KILL -x bpftrace >/dev/null 2>&1 || true

  mapfile -t nss < <(ip netns list | awk '{print $1}' | grep -E '^S[0-9]+_[0-9]+$|^lst[0-9]+$|^inj[0-9]+$|^bench_listener_[0-9]+$|^bench4$|^bench6$|^rb_ns[0-9]+$' || true)
  for ns in "${nss[@]}"; do
    ip netns pids "$ns" 2>/dev/null | xargs -r kill -TERM >/dev/null 2>&1 || true
  done
  sleep 1
  for ns in "${nss[@]}"; do
    ip netns pids "$ns" 2>/dev/null | xargs -r kill -KILL >/dev/null 2>&1 || true
    ip netns del "$ns" >/dev/null 2>&1 || true
  done

  for link in injh0 hls1584h0 h4 h6; do
    ip link del "$link" >/dev/null 2>&1 || true
  done
}

assert_clean() {
  local remain
  remain=$(ip netns list | awk '{print $1}' | grep -E '^S[0-9]+_[0-9]+$|^lst[0-9]+$|^inj[0-9]+$|^bench_listener_[0-9]+$|^bench4$|^bench6$|^rb_ns[0-9]+$' | wc -l || true)
  if [[ "$remain" != "0" ]]; then
    echo "实验 netns 未清空: $remain" >&2
    exit 2
  fi
}

trap 'stop_heartbeat' EXIT

log "output_root=$OUT_DIR"
log "cleanup residual injector/listener state"
cleanup_runtime_artifacts
assert_clean
start_heartbeat

for t in $INJECTOR_THREADS; do
  log "injector baseline start threads=$t"
  FIB_PROBE=1 \
  FIB_PROTO="$FIB_PROTO" \
  FIB_IDLE_MS="$FIB_IDLE_MS" \
  FIB_MAX_SEC="$FIB_MAX_SEC" \
  LISTENERS=0 \
  COUNT="$INJECTOR_COUNT" \
  THREADS="$t" \
  BATCH="$INJECTOR_BATCH" \
  VERIFY_TIMEOUT_SEC=1 \
  "$RUN_SCRIPT" "${OUT_DIR}/injector/t${t}"
  assert_clean
  log "injector baseline done threads=$t"
done

for listeners in $LISTENER_COUNTS; do
  log "listener sweep start listeners=$listeners"
  FIB_PROBE=1 \
  FIB_PROTO="$FIB_PROTO" \
  FIB_IDLE_MS="$FIB_IDLE_MS" \
  FIB_MAX_SEC="$FIB_MAX_SEC" \
  LISTENERS="$listeners" \
  COUNT="$LISTENER_COUNT" \
  THREADS=1 \
  BATCH="$LISTENER_BATCH" \
  VERIFY_TIMEOUT_SEC=900 \
  "$RUN_SCRIPT" "${OUT_DIR}/listener/l${listeners}"
  assert_clean
  log "listener sweep done listeners=$listeners"
done

log "suite complete"
