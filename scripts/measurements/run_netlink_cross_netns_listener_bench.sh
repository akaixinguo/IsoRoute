#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_netlink_cross_netns_listener_bench.sh [OUT_DIR]

默认行为:
  1. 自动构建 netlink-injector / netlink-subscriber（如果缺失）
  2. 创建 1 个 injector netns
  3. 创建 1584 个 listener netns，并在每个 netns 中启动 1 个 RTNL route listener
  4. 校验每个 listener netns 中的订阅 socket 是否就绪
  5. 在 injector netns 中执行一次 IPv4 路由注入
  6. 输出 meta.csv / injector.log / summary.txt / listener_verify.csv

说明:
  - 这是“跨 netns 全局耦合”版本。
  - listener 与 injector 不在同一个 netns。
  - listener netns 默认只起 loopback，不创建数据接口；它们的作用是制造跨 netns RTNL 订阅负载。

可通过环境变量调整:
  LISTENERS=1584
  COUNT=100000
  THREADS=1
  INJECTOR_PROCESSES=1
  INJECTOR_THREADS_PER_PROCESS=1
  INJECTOR_COUNT_MODE=total
  BATCH=1
  TABLE=10000
  TABLE_MODE=shared
  GROUP_MASK=0x40
  PREFIX=10.0.0.0/24
  STRIDE=1
  NEXTHOP=192.0.2.1
  ACK=off
  VERIFY_TIMEOUT_SEC=120
  RCVBUF=4194304
  FIB_PROBE=1
  FIB_PROTO=static
  FIB_IDLE_MS=1000
  FIB_MAX_SEC=1800
  FIB_READY_TIMEOUT=20
  KEEP_NS=0
  INJECT_NS=inj1584
  LISTENER_NS_PREFIX=lst
  INJECT_AFFINITY=""

输出:
  OUT_DIR/meta.csv
  OUT_DIR/injector.log
  OUT_DIR/injector.cmd
  OUT_DIR/listener_pids.csv
  OUT_DIR/listener_verify.csv
  OUT_DIR/summary.txt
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
OUT_DIR="${1:-/tmp/netlink_cross_netns_scale_$(date +%Y%m%d_%H%M%S)}"
BIN_SUB="${ROOT_DIR}/bin/netlink-subscriber"
BIN_INJ="${ROOT_DIR}/bin/netlink-injector"

LISTENERS="${LISTENERS:-1584}"
COUNT="${COUNT:-100000}"
THREADS="${THREADS:-1}"
INJECTOR_PROCESSES="${INJECTOR_PROCESSES:-1}"
INJECTOR_THREADS_PER_PROCESS="${INJECTOR_THREADS_PER_PROCESS:-1}"
INJECTOR_COUNT_MODE="${INJECTOR_COUNT_MODE:-total}"
BATCH="${BATCH:-1}"
TABLE="${TABLE:-10000}"
TABLE_MODE="${TABLE_MODE:-shared}"
GROUP_MASK="${GROUP_MASK:-0x40}"
PREFIX="${PREFIX:-10.0.0.0/24}"
STRIDE="${STRIDE:-1}"
NEXTHOP="${NEXTHOP:-192.0.2.1}"
ACK="${ACK:-off}"
VERIFY_TIMEOUT_SEC="${VERIFY_TIMEOUT_SEC:-120}"
RCVBUF="${RCVBUF:-4194304}"
FIB_PROBE="${FIB_PROBE:-1}"
FIB_PROTO="${FIB_PROTO:-static}"
FIB_IDLE_MS="${FIB_IDLE_MS:-1000}"
FIB_MAX_SEC="${FIB_MAX_SEC:-1800}"
FIB_READY_TIMEOUT="${FIB_READY_TIMEOUT:-20}"
KEEP_NS="${KEEP_NS:-0}"
INJECT_NS="${INJECT_NS:-inj1584}"
LISTENER_NS_PREFIX="${LISTENER_NS_PREFIX:-lst}"
INJECT_AFFINITY="${INJECT_AFFINITY:-}"
PRE_INJECT_READY_FILE="${PRE_INJECT_READY_FILE:-}"
PRE_INJECT_WAIT_FILE="${PRE_INJECT_WAIT_FILE:-}"
PRE_INJECT_TIMEOUT_SEC="${PRE_INJECT_TIMEOUT_SEC:-0}"

HOST_IF="${HOST_IF:-injh0}"
PEER_IF="${PEER_IF:-injn0}"
HOST_IPV4="${HOST_IPV4:-192.0.2.1/24}"
PEER_IPV4="${PEER_IPV4:-192.0.2.2/24}"
BASE_PREFIX_MODE="${BASE_PREFIX_MODE:-network}"
FIB_WINDOW_TMPL="${ROOT_DIR}/scripts/measurements/baseline_fib_window.bt.tmpl"
FIB_PROBE_PID=""

for v in LISTENERS COUNT THREADS INJECTOR_PROCESSES INJECTOR_THREADS_PER_PROCESS BATCH TABLE VERIFY_TIMEOUT_SEC RCVBUF FIB_PROBE FIB_IDLE_MS FIB_MAX_SEC FIB_READY_TIMEOUT PRE_INJECT_TIMEOUT_SEC STRIDE; do
  if ! [[ "${!v}" =~ ^[0-9]+$ ]]; then
    echo "非法整数参数: $v=${!v}" >&2
    exit 2
  fi
done

if (( LISTENERS < 0 || COUNT <= 0 || THREADS <= 0 || INJECTOR_PROCESSES <= 0 || INJECTOR_THREADS_PER_PROCESS <= 0 || BATCH <= 0 || TABLE <= 0 )); then
  echo "LISTENERS 必须 >= 0，COUNT/THREADS/INJECTOR_PROCESSES/INJECTOR_THREADS_PER_PROCESS/BATCH/TABLE 必须 > 0" >&2
  exit 2
fi

if [[ "$INJECTOR_COUNT_MODE" != "total" && "$INJECTOR_COUNT_MODE" != "per-process" ]]; then
  echo "INJECTOR_COUNT_MODE 必须是 total 或 per-process" >&2
  exit 2
fi

mkdir -p "$OUT_DIR"
PID_FILE="$OUT_DIR/listener_pids.csv"
VERIFY_CSV="$OUT_DIR/listener_verify.csv"
NS_FILE="$OUT_DIR/listener_names.txt"
INJECT_LOG="$OUT_DIR/injector.log"
SUMMARY_TXT="$OUT_DIR/summary.txt"
META_CSV="$OUT_DIR/meta.csv"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$SUMMARY_TXT"
}

# #region debug-point A:bench-event-reporting
debug_emit() {
  local hypothesis_id="$1"
  local msg="$2"
  local data_json="${3:-{}}"
  python3 - "$hypothesis_id" "$msg" "$data_json" <<'PY' || true
import json
import sys
from pathlib import Path
import urllib.request

hypothesis_id, msg, data_json = sys.argv[1], sys.argv[2], sys.argv[3]
env_path = Path(".dbg/fig3b-injector-drop.env")
url = "http://127.0.0.1:7777/event"
session_id = "fig3b-injector-drop"
run_id = "pre-fix"
if env_path.exists():
    for line in env_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if line.startswith("DEBUG_SERVER_URL="):
            url = line.split("=", 1)[1]
        elif line.startswith("DEBUG_SESSION_ID="):
            session_id = line.split("=", 1)[1]
payload = {
    "sessionId": session_id,
    "runId": run_id,
    "hypothesisId": hypothesis_id,
    "location": "run_netlink_cross_netns_listener_bench.sh",
    "msg": f"[DEBUG] {msg}",
    "data": {"raw": data_json},
}
req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
urllib.request.urlopen(req, timeout=2).read()
PY
}
# #endregion

listener_ns_name() {
  local idx="$1"
  printf '%s%04d' "$LISTENER_NS_PREFIX" "$idx"
}

cleanup() {
  set +e
  if [[ -n "${FIB_PROBE_PID:-}" ]]; then
    kill "$FIB_PROBE_PID" >/dev/null 2>&1 || true
    wait "$FIB_PROBE_PID" 2>/dev/null || true
    FIB_PROBE_PID=""
  fi
  if [[ -f "$PID_FILE" ]]; then
    awk -F',' 'NR > 1 { print $2 }' "$PID_FILE" | while IFS= read -r pid; do
      [[ -n "${pid// }" ]] || continue
      kill -TERM "$pid" >/dev/null 2>&1 || true
    done
    sleep 0.5
    awk -F',' 'NR > 1 { print $2 }' "$PID_FILE" | while IFS= read -r pid; do
      [[ -n "${pid// }" ]] || continue
      kill -KILL "$pid" >/dev/null 2>&1 || true
    done
  fi

  if [[ "$KEEP_NS" != "1" && -f "$NS_FILE" ]]; then
    tac "$NS_FILE" | while IFS= read -r ns; do
      [[ -n "${ns// }" ]] || continue
      ip netns del "$ns" >/dev/null 2>&1 || true
    done
  fi

  if [[ "$KEEP_NS" != "1" ]]; then
    ip netns del "$INJECT_NS" >/dev/null 2>&1 || true
    ip link del "$HOST_IF" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "缺少命令: $1" >&2
    exit 3
  }
}

need_cmd ip
need_cmd make
need_cmd python3
if (( FIB_PROBE )); then
  need_cmd bpftrace
fi

raise_nofile_limit() {
  local hard_limit
  hard_limit=$(ulimit -Hn 2>/dev/null || echo "")
  [[ "$hard_limit" =~ ^[0-9]+$ ]] || return 0
  ulimit -Sn "$hard_limit" 2>/dev/null || true
}

raise_nofile_limit

target_total_count() {
  if (( INJECTOR_PROCESSES > 1 )) && [[ "$INJECTOR_COUNT_MODE" == "per-process" ]]; then
    echo $((COUNT * INJECTOR_PROCESSES))
  else
    echo "$COUNT"
  fi
}

ensure_bins() {
  if [[ ! -x "$BIN_SUB" ]]; then
    log "build netlink-subscriber"
    make -C "$ROOT_DIR/tools/netlink_subscriber" build >/dev/null
  fi
  if [[ ! -x "$BIN_INJ" ]]; then
    log "build netlink-injector"
    make -C "$ROOT_DIR/tools/netlink_injector" build >/dev/null
  fi
}

setup_injector_netns() {
  ip netns del "$INJECT_NS" >/dev/null 2>&1 || true
  ip link del "$HOST_IF" >/dev/null 2>&1 || true

  ip netns add "$INJECT_NS"
  ip link add "$HOST_IF" type veth peer name "$PEER_IF"
  ip link set "$PEER_IF" netns "$INJECT_NS"

  ip addr add "$HOST_IPV4" dev "$HOST_IF"
  ip link set "$HOST_IF" up

  ip netns exec "$INJECT_NS" ip link set lo up
  ip netns exec "$INJECT_NS" ip link set "$PEER_IF" up
  ip netns exec "$INJECT_NS" ip addr add "$PEER_IPV4" dev "$PEER_IF"
  ip netns exec "$INJECT_NS" ip route flush table "$TABLE" >/dev/null 2>&1 || true
}

create_listener_netns() {
  local idx ns
  : >"$NS_FILE"
  if (( LISTENERS == 0 )); then
    return 0
  fi
  for ((idx = 1; idx <= LISTENERS; idx++)); do
    ns="$(listener_ns_name "$idx")"
    ip netns del "$ns" >/dev/null 2>&1 || true
    ip netns add "$ns"
    ip netns exec "$ns" ip link set lo up
    printf '%s\n' "$ns" >>"$NS_FILE"
    if (( idx % 200 == 0 || idx == LISTENERS )); then
      log "created listener netns: $idx/$LISTENERS"
    fi
  done
}

launch_listeners() {
  local idx ns pid
  : >"$PID_FILE"
  echo "ns_name,pid" >"$PID_FILE"
  if (( LISTENERS == 0 )); then
    return 0
  fi

  for ((idx = 1; idx <= LISTENERS; idx++)); do
    ns="$(listener_ns_name "$idx")"
    ip netns exec "$ns" "$BIN_SUB" --groups "$GROUP_MASK" --rcvbuf "$RCVBUF" \
      > /dev/null 2>>"$OUT_DIR/listener.stderr" &
    pid="$!"
    echo "$ns,$pid" >>"$PID_FILE"
    if (( idx % 200 == 0 || idx == LISTENERS )); then
      log "started listeners: $idx/$LISTENERS"
    fi
  done
}

verify_socket_count_in_ns() {
  local ns="$1"
  ip netns exec "$ns" python3 - "$GROUP_MASK" <<'PY'
import sys
want = int(sys.argv[1], 0)
count = 0
with open('/proc/net/netlink', 'r', encoding='utf-8', errors='replace') as f:
    next(f)
    for line in f:
        parts = line.split()
        if len(parts) < 4:
            continue
        proto = int(parts[1], 16)
        pid = int(parts[2], 10)
        groups = int(parts[3], 16)
        if proto == 0 and pid != 0 and (groups & want):
            count += 1
print(count)
PY
}

verify_listeners_once() {
  local idx ns cnt ready_ns total_sockets
  ready_ns=0
  total_sockets=0
  : >"$VERIFY_CSV"
  echo "ns_name,sockets" >"$VERIFY_CSV"

  for ((idx = 1; idx <= LISTENERS; idx++)); do
    ns="$(listener_ns_name "$idx")"
    cnt="$(verify_socket_count_in_ns "$ns")"
    echo "$ns,$cnt" >>"$VERIFY_CSV"
    total_sockets=$((total_sockets + cnt))
    if [[ "$cnt" == "1" ]]; then
      ready_ns=$((ready_ns + 1))
    fi
  done

  VERIFIED_NS="$ready_ns"
  VERIFIED_SOCKETS="$total_sockets"
}

wait_for_listeners() {
  local start_ts
  if (( LISTENERS == 0 )); then
    VERIFIED_NS=0
    VERIFIED_SOCKETS=0
    return 0
  fi
  start_ts=$(date +%s)
  while true; do
    verify_listeners_once
    log "listener verify: ready_ns=$VERIFIED_NS/$LISTENERS total_sockets=$VERIFIED_SOCKETS"
    if [[ "${VERIFIED_NS:-0}" == "$LISTENERS" && "${VERIFIED_SOCKETS:-0}" == "$LISTENERS" ]]; then
      return 0
    fi
    if (( $(date +%s) - start_ts >= VERIFY_TIMEOUT_SEC )); then
      echo "listener verify timeout: ready_ns=${VERIFIED_NS:-0} total_sockets=${VERIFIED_SOCKETS:-0} target=$LISTENERS" >&2
      return 1
    fi
    sleep 1
  done
}

wait_for_pre_inject_gate() {
  local start_ts
  [[ -n "$PRE_INJECT_READY_FILE" ]] && : >"$PRE_INJECT_READY_FILE"
  [[ -z "$PRE_INJECT_WAIT_FILE" ]] && return 0

  log "pre-inject gate armed wait_file=$PRE_INJECT_WAIT_FILE"
  start_ts=$(date +%s)
  while [[ ! -e "$PRE_INJECT_WAIT_FILE" ]]; do
    if (( PRE_INJECT_TIMEOUT_SEC > 0 )) && (( $(date +%s) - start_ts >= PRE_INJECT_TIMEOUT_SEC )); then
      echo "pre-inject gate timeout: wait_file=$PRE_INJECT_WAIT_FILE timeout=${PRE_INJECT_TIMEOUT_SEC}s" >&2
      return 1
    fi
    sleep 1
  done
  log "pre-inject gate released wait_file=$PRE_INJECT_WAIT_FILE"
}

run_injector() {
  local oif
  local total_target
  local -a cmd
  oif="$(ip netns exec "$INJECT_NS" cat "/sys/class/net/${PEER_IF}/ifindex")"
  total_target="$(target_total_count)"

  if (( INJECTOR_PROCESSES > 1 )); then
    local proc_idx proc_begin proc_end proc_count
    local proc_base_prefix
    local proc_log_dir="$OUT_DIR/injector_parts"
    local start_ns end_ns elapsed_s
    local -a pids=()
    local -a statuses=()

    if [[ "$TABLE_MODE" != "shared" ]]; then
      echo "multi-process injector currently requires TABLE_MODE=shared" >&2
      return 1
    fi

    mkdir -p "$proc_log_dir"
    : >"$OUT_DIR/injector.cmd"
    start_ns=$(date +%s%N)

    for ((proc_idx = 0; proc_idx < INJECTOR_PROCESSES; proc_idx++)); do
      if [[ "$INJECTOR_COUNT_MODE" == "per-process" ]]; then
        proc_begin=$(( COUNT * proc_idx ))
        proc_count="$COUNT"
      else
        proc_begin=$(( COUNT * proc_idx / INJECTOR_PROCESSES ))
        proc_end=$(( COUNT * (proc_idx + 1) / INJECTOR_PROCESSES ))
        proc_count=$(( proc_end - proc_begin ))
      fi
      (( proc_count > 0 )) || continue
      proc_base_prefix="$(prefix_for_start_index "$proc_begin")"

      cmd=(
        ip netns exec "$INJECT_NS" "$BIN_INJ"
        --mode add
        --count "$proc_count"
        --threads "$INJECTOR_THREADS_PER_PROCESS"
        --batch "$BATCH"
        --table "$TABLE"
        --table-mode "$TABLE_MODE"
        --base-prefix "$proc_base_prefix"
        --prefix-mode "$BASE_PREFIX_MODE"
        --nexthop "${NEXTHOP%/*}"
        --oif "$oif"
        --ack "$ACK"
      )

      if [[ -n "$INJECT_AFFINITY" ]]; then
        cmd+=(--affinity "$INJECT_AFFINITY")
      fi

      printf 'proc=%d begin=%d count=%d command=%s\n' "$proc_idx" "$proc_begin" "$proc_count" "${cmd[*]}" >>"$OUT_DIR/injector.cmd"
      "${cmd[@]}" >"$proc_log_dir/proc$(printf '%04d' "$proc_idx").log" 2>"$proc_log_dir/proc$(printf '%04d' "$proc_idx").err" &
      pids+=("$!")
    done

    for pid in "${pids[@]}"; do
      if wait "$pid"; then
        statuses+=("0")
      else
        statuses+=("$?")
      fi
    done

    end_ns=$(date +%s%N)
    elapsed_s="$(python3 - "$start_ns" "$end_ns" <<'PY'
import sys
start_ns = int(sys.argv[1])
end_ns = int(sys.argv[2])
print(f"{(end_ns - start_ns) / 1_000_000_000:.6f}")
PY
)"
    aggregate_injector_logs "$proc_log_dir" "$elapsed_s" "$INJECTOR_PROCESSES" "$INJECTOR_THREADS_PER_PROCESS" "$INJECTOR_COUNT_MODE" "$total_target"

    for status in "${statuses[@]}"; do
      if [[ "$status" != "0" ]]; then
        return 1
      fi
    done
    return 0
  fi

  cmd=(
    ip netns exec "$INJECT_NS" "$BIN_INJ"
    --mode add
    --count "$COUNT"
    --threads "$THREADS"
    --batch "$BATCH"
    --table "$TABLE"
    --table-mode "$TABLE_MODE"
    --base-prefix "$PREFIX"
    --prefix-mode "$BASE_PREFIX_MODE"
    --nexthop "${NEXTHOP%/*}"
    --oif "$oif"
    --ack "$ACK"
  )

  if [[ -n "$INJECT_AFFINITY" ]]; then
    cmd+=(--affinity "$INJECT_AFFINITY")
  fi

  printf '%s\n' "command=${cmd[*]}" >"$OUT_DIR/injector.cmd"
  # #region debug-point B:injector-command
  debug_emit "B" "starting injector command" "{\"out_dir\":\"$OUT_DIR\",\"listeners\":$LISTENERS,\"configured_count\":$COUNT,\"total_target_count\":$total_target,\"count_mode\":\"$INJECTOR_COUNT_MODE\",\"threads\":$THREADS,\"batch\":$BATCH,\"table\":$TABLE}"
  # #endregion
  "${cmd[@]}" | tee "$INJECT_LOG"
}

build_fib_proto_cond() {
  local cond="0"
  local p
  IFS=',' read -r -a _protos <<<"$FIB_PROTO"
  for p in "${_protos[@]}"; do
    p="${p// }"
    [[ -z "$p" ]] && continue
    case "$p" in
      static) p=4 ;;
      kernel) p=2 ;;
      boot) p=3 ;;
      zebra) p=11 ;;
      ospf) p=188 ;;
    esac
    [[ "$p" =~ ^[0-9]+$ ]] || {
      echo "非法 FIB_PROTO: $p" >&2
      exit 2
    }
    cond="$cond || \$proto == $p"
  done
  printf '%s' "$cond"
}

start_fib_probe() {
  local bt_file="$OUT_DIR/fib_window.bt"
  local proto_cond
  proto_cond=$(build_fib_proto_cond)
  sed \
    -e "s/{{PROTO_COND}}/${proto_cond}/g" \
    -e "s/{{IDLE_MS}}/${FIB_IDLE_MS}/g" \
    -e "s/{{MAX_SEC}}/${FIB_MAX_SEC}/g" \
    "$FIB_WINDOW_TMPL" >"$bt_file"
  printf 'fib_proto=%s\n' "$FIB_PROTO" >"$OUT_DIR/fib_probe.txt"
  bpftrace -q "$bt_file" >"$OUT_DIR/fib_window.raw" 2>"$OUT_DIR/fib_window.err" &
  FIB_PROBE_PID=$!
  local i
  for i in $(seq 1 "$FIB_READY_TIMEOUT"); do
    if grep -q "READY" "$OUT_DIR/fib_window.raw" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$FIB_PROBE_PID" 2>/dev/null; then
      log "fib_probe exited prematurely, see $OUT_DIR/fib_window.err"
      FIB_PROBE_PID=""
      return 1
    fi
    sleep 1
  done
  log "fib_probe did not become READY within ${FIB_READY_TIMEOUT}s"
  kill "$FIB_PROBE_PID" >/dev/null 2>&1 || true
  wait "$FIB_PROBE_PID" 2>/dev/null || true
  FIB_PROBE_PID=""
  return 1
}

parse_fib_probe() {
  local raw="$OUT_DIR/fib_window.raw"
  python3 - "$raw" "$OUT_DIR/fib_window.csv" <<'PY'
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
with open(csv_path, "w", encoding="utf-8") as f:
    f.write("fib_routes,fib_window_ms,fib_window_s,fib_rps\n")
    if parsed:
        routes, window_ms = parsed
        window_s = window_ms / 1000.0
        rps = routes / window_s if window_s > 0 else 0.0
        f.write(f"{routes},{window_ms},{window_s:.6f},{rps:.2f}\n")
    else:
        f.write("0,0,0.000000,0.00\n")
        print(f"WARNING: no FINAL line in {raw_path}", file=sys.stderr)
PY
}

finish_fib_probe() {
  if [[ -z "${FIB_PROBE_PID:-}" ]]; then
    return 0
  fi
  local deadline=$((SECONDS + FIB_MAX_SEC + 10))
  while kill -0 "$FIB_PROBE_PID" 2>/dev/null; do
    if (( SECONDS > deadline )); then
      log "fib_probe timeout, killing"
      kill "$FIB_PROBE_PID" >/dev/null 2>&1 || true
      break
    fi
    sleep 1
  done
  wait "$FIB_PROBE_PID" 2>/dev/null || true
  FIB_PROBE_PID=""
  parse_fib_probe
}

read_fib_metric() {
  local key="$1"
  python3 - "$OUT_DIR/fib_window.csv" "$key" <<'PY'
import csv
import sys

path, key = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8", newline="") as f:
        row = next(csv.DictReader(f), {})
except FileNotFoundError:
    row = {}
print(row.get(key, ""))
PY
}

parse_metric() {
  local key="$1"
  awk -F':' -v k="$key" '
    $1 ~ ("^[[:space:]]*" k "$") {
      val=$2
      sub(/^[[:space:]]+/, "", val)
      print val
    }
  ' "$INJECT_LOG" | tail -n1
}

parse_metric_from_file() {
  local path="$1"
  local key="$2"
  awk -F':' -v k="$key" '
    $1 ~ ("^[[:space:]]*" k "$") {
      val=$2
      sub(/^[[:space:]]+/, "", val)
      print val
    }
  ' "$path" | tail -n1
}

prefix_for_start_index() {
  local start_idx="$1"
  python3 - "$PREFIX" "$BASE_PREFIX_MODE" "$start_idx" "$STRIDE" <<'PY'
import ipaddress
import sys

cidr, mode, start_idx, stride = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
net = ipaddress.IPv4Network(cidr, strict=False)
base = int(net.network_address)
plen = net.prefixlen

if mode == "network":
    step = 1 if plen == 32 else 1 << (32 - plen)
    value = base + start_idx * step
elif mode == "host":
    if plen != 32:
        raise SystemExit("host prefix mode requires /32")
    value = base + start_idx
elif mode == "stride":
    step = stride or 1
    value = base + start_idx * step
    if plen != 0:
        value &= ((0xFFFFFFFF << (32 - plen)) & 0xFFFFFFFF)
else:
    raise SystemExit(f"unsupported prefix mode: {mode}")

if value < 0 or value > 0xFFFFFFFF:
    raise SystemExit("prefix range overflow")

print(f"{ipaddress.IPv4Address(value)}/{plen}")
PY
}

aggregate_injector_logs() {
  local log_dir="$1"
  local elapsed_s="$2"
  local process_count="$3"
  local threads_per_process="$4"
  local count_mode="$5"
  local total_target_count="$6"
  python3 - "$log_dir" "$INJECT_LOG" "$elapsed_s" "$process_count" "$threads_per_process" "$count_mode" "$total_target_count" <<'PY'
import math
import re
import sys
from pathlib import Path

log_dir = Path(sys.argv[1])
out_path = Path(sys.argv[2])
elapsed_s = float(sys.argv[3])
process_count = int(sys.argv[4])
threads_per_process = int(sys.argv[5])
count_mode = sys.argv[6]
total_target_count = int(sys.argv[7])

metric_pattern = re.compile(r"^\s*([a-zA-Z_]+):\s+(.+?)\s*$", re.MULTILINE)

totals = {
    "routes_sent": 0.0,
    "batches_sent": 0.0,
    "send_errors": 0.0,
    "recv_errors": 0.0,
}
part_logs = sorted(log_dir.glob("proc*.log"))
if not part_logs:
    raise SystemExit("no injector part logs found")

for path in part_logs:
    text = path.read_text(encoding="utf-8", errors="replace")
    metrics = {m.group(1): m.group(2).strip() for m in metric_pattern.finditer(text)}
    for key in ("routes_sent", "batches_sent", "send_errors", "recv_errors"):
        raw = metrics.get(key, "0").split()[0]
        totals[key] += float(raw)

routes_per_s = totals["routes_sent"] / elapsed_s if elapsed_s > 0 else 0.0
batches_per_s = totals["batches_sent"] / elapsed_s if elapsed_s > 0 else 0.0

out_path.write_text(
    "\n".join(
        [
            "summary",
            f"  injector_processes: {process_count}",
            f"  threads_per_process: {threads_per_process}",
            f"  injector_count_mode: {count_mode}",
            f"  total_target_count: {total_target_count}",
            f"  elapsed_s: {elapsed_s:.6f}",
            f"  routes_sent: {int(totals['routes_sent'])}",
            f"  routes_per_s: {routes_per_s:.2f}",
            f"  batches_per_s: {batches_per_s:.2f}",
            f"  send_errors: {int(totals['send_errors'])}",
            f"  recv_errors: {int(totals['recv_errors'])}",
        ]
    )
    + "\n",
    encoding="utf-8",
)
PY
}

route_count_in_table() {
  local total=0
  local tab
  if [[ "$TABLE_MODE" == "per-thread" ]]; then
    for ((tab = TABLE; tab < TABLE + THREADS; tab++)); do
      total=$((total + $(ip netns exec "$INJECT_NS" sh -lc "ip route show table $tab | wc -l")))
    done
    echo "$total"
    return 0
  fi
  ip netns exec "$INJECT_NS" sh -lc "ip route show table $TABLE | wc -l"
}

write_meta() {
  local elapsed_s routes_sent routes_per_s batches_per_s send_errors recv_errors route_count total_target
  local fib_routes fib_window_ms fib_window_s fib_rps
  total_target="$(target_total_count)"
  elapsed_s="$(parse_metric "elapsed_s")"
  routes_sent="$(parse_metric "routes_sent")"
  routes_per_s="$(parse_metric "routes_per_s")"
  batches_per_s="$(parse_metric "batches_per_s")"
  send_errors="$(parse_metric "send_errors")"
  recv_errors="$(parse_metric "recv_errors")"
  route_count="$(route_count_in_table)"
  fib_routes="$(read_fib_metric "fib_routes")"
  fib_window_ms="$(read_fib_metric "fib_window_ms")"
  fib_window_s="$(read_fib_metric "fib_window_s")"
  fib_rps="$(read_fib_metric "fib_rps")"

  # #region debug-point C:bench-result
  debug_emit "C" "captured benchmark result" "{\"out_dir\":\"$OUT_DIR\",\"listeners\":$LISTENERS,\"verified_listener_ns\":${VERIFIED_NS:-0},\"configured_count\":$COUNT,\"total_target_count\":$total_target,\"count_mode\":\"$INJECTOR_COUNT_MODE\",\"threads\":$THREADS,\"batch\":$BATCH,\"elapsed_s\":\"$elapsed_s\",\"routes_per_s\":\"$routes_per_s\",\"fib_window_s\":\"$fib_window_s\",\"fib_rps\":\"$fib_rps\"}"
  # #endregion

  {
    echo "key,value"
    echo "injector_ns,$INJECT_NS"
    echo "listeners,$LISTENERS"
    echo "verified_listener_ns,${VERIFIED_NS:-0}"
    echo "verified_listener_sockets,${VERIFIED_SOCKETS:-0}"
    echo "configured_count,$COUNT"
    echo "injector_count_mode,$INJECTOR_COUNT_MODE"
    echo "total_target_count,$total_target"
    echo "threads,$THREADS"
    echo "injector_processes,$INJECTOR_PROCESSES"
    echo "threads_per_process,$INJECTOR_THREADS_PER_PROCESS"
    echo "batch,$BATCH"
    echo "table,$TABLE"
    echo "table_mode,$TABLE_MODE"
    echo "group_mask,$GROUP_MASK"
    echo "prefix,$PREFIX"
    echo "nexthop,$NEXTHOP"
    echo "ack,$ACK"
    echo "fib_probe,$FIB_PROBE"
    echo "fib_proto,$FIB_PROTO"
    echo "elapsed_s,$elapsed_s"
    echo "routes_sent,$routes_sent"
    echo "routes_per_s,$routes_per_s"
    echo "batches_per_s,$batches_per_s"
    echo "send_errors,$send_errors"
    echo "recv_errors,$recv_errors"
    echo "routes_in_table,$route_count"
    echo "fib_routes,$fib_routes"
    echo "fib_window_ms,$fib_window_ms"
    echo "fib_window_s,$fib_window_s"
    echo "fib_rps,$fib_rps"
  } >"$META_CSV"

  {
    echo "实验完成"
    echo "  injector_ns:             $INJECT_NS"
    echo "  listener_netns:          $LISTENERS"
    echo "  verified_listener_ns:    ${VERIFIED_NS:-0}"
    echo "  verified_listener_sock:  ${VERIFIED_SOCKETS:-0}"
    echo "  configured_count:        $COUNT"
    echo "  injector_count_mode:     $INJECTOR_COUNT_MODE"
    echo "  total_target_count:      $total_target"
    echo "  routes_in_table:         $route_count"
    echo "  fib_routes:              $fib_routes"
    echo "  fib_window_s:            $fib_window_s"
    echo "  fib_rps:                 $fib_rps"
    echo "  elapsed_s:               $elapsed_s"
    echo "  routes_sent:             $routes_sent"
    echo "  routes_per_s:            $routes_per_s"
    echo "  batches_per_s:           $batches_per_s"
    echo "  send_errors:             $send_errors"
    echo "  recv_errors:             $recv_errors"
    echo "  out_dir:                 $OUT_DIR"
  } | tee -a "$SUMMARY_TXT"
}

: >"$SUMMARY_TXT"
ensure_bins
# #region debug-point A:bench-params
debug_emit "A" "benchmark parameters ready" "{\"out_dir\":\"$OUT_DIR\",\"listeners\":$LISTENERS,\"configured_count\":$COUNT,\"count_mode\":\"$INJECTOR_COUNT_MODE\",\"total_target_count\":$(target_total_count),\"threads\":$THREADS,\"batch\":$BATCH,\"fib_probe\":$FIB_PROBE,\"fib_proto\":\"$FIB_PROTO\"}"
# #endregion
log "setup injector netns: $INJECT_NS"
setup_injector_netns
log "create listener netns: count=$LISTENERS"
create_listener_netns
log "launch listener processes"
launch_listeners
wait_for_listeners
wait_for_pre_inject_gate
if (( FIB_PROBE )); then
  log "start fib_probe: proto=$FIB_PROTO"
  start_fib_probe
fi
log "run injector in $INJECT_NS: configured_count=$COUNT total_target_count=$(target_total_count) count_mode=$INJECTOR_COUNT_MODE threads=$THREADS batch=$BATCH table=$TABLE"
run_injector
if (( FIB_PROBE )); then
  finish_fib_probe
fi
write_meta
