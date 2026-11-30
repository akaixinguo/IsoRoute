#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_netlink_listener_scale_bench.sh [OUT_DIR]

默认行为:
  1. 自动构建 netlink-injector / netlink-subscriber（如果缺失）
  2. 创建一个独立实验 netns 与一对 veth
  3. 在同一个 netns 内启动 1584 个 RTNL route listeners
  4. 校验 /proc/net/netlink 中实际订阅 socket 数
  5. 运行一次 IPv4 路由注入并保存吞吐结果
  6. 输出 meta.csv / injector.log / summary.txt

可通过环境变量调整:
  LISTENERS=1584
  COUNT=100000
  THREADS=1
  BATCH=1
  TABLE=10000
  TABLE_MODE=shared
  GROUP_MASK=0x40
  PREFIX=10.0.0.0/24
  NEXTHOP=192.0.2.1
  ACK=off
  VERIFY_TIMEOUT_SEC=60
  RCVBUF=4194304
  KEEP_NS=0
  NS_NAME=bench_listener_1584
  INJECT_AFFINITY=""

输出:
  OUT_DIR/meta.csv
  OUT_DIR/injector.log
  OUT_DIR/listener_pids.txt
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
OUT_DIR="${1:-/tmp/netlink_listener_scale_$(date +%Y%m%d_%H%M%S)}"
BIN_SUB="${ROOT_DIR}/bin/netlink-subscriber"
BIN_INJ="${ROOT_DIR}/bin/netlink-injector"

LISTENERS="${LISTENERS:-1584}"
COUNT="${COUNT:-100000}"
THREADS="${THREADS:-1}"
BATCH="${BATCH:-1}"
TABLE="${TABLE:-10000}"
TABLE_MODE="${TABLE_MODE:-shared}"
GROUP_MASK="${GROUP_MASK:-0x40}"
PREFIX="${PREFIX:-10.0.0.0/24}"
NEXTHOP="${NEXTHOP:-192.0.2.1}"
ACK="${ACK:-off}"
VERIFY_TIMEOUT_SEC="${VERIFY_TIMEOUT_SEC:-60}"
RCVBUF="${RCVBUF:-4194304}"
KEEP_NS="${KEEP_NS:-0}"
NS_NAME="${NS_NAME:-bench_listener_1584}"
INJECT_AFFINITY="${INJECT_AFFINITY:-}"

HOST_IF="${HOST_IF:-hls1584h0}"
PEER_IF="${PEER_IF:-hls1584n0}"
HOST_IPV4="${HOST_IPV4:-192.0.2.1/24}"
PEER_IPV4="${PEER_IPV4:-192.0.2.2/24}"
BASE_PREFIX_MODE="${BASE_PREFIX_MODE:-network}"

for v in LISTENERS COUNT THREADS BATCH TABLE VERIFY_TIMEOUT_SEC RCVBUF; do
  if ! [[ "${!v}" =~ ^[0-9]+$ ]]; then
    echo "非法整数参数: $v=${!v}" >&2
    exit 2
  fi
done

if (( LISTENERS <= 0 || COUNT <= 0 || THREADS <= 0 || BATCH <= 0 || TABLE <= 0 )); then
  echo "LISTENERS/COUNT/THREADS/BATCH/TABLE 必须 > 0" >&2
  exit 2
fi

mkdir -p "$OUT_DIR"
PID_FILE="$OUT_DIR/listener_pids.txt"
INJECT_LOG="$OUT_DIR/injector.log"
SUMMARY_TXT="$OUT_DIR/summary.txt"
META_CSV="$OUT_DIR/meta.csv"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$SUMMARY_TXT"
}

cleanup() {
  set +e
  if [[ -f "$PID_FILE" ]]; then
    while IFS= read -r pid; do
      [[ -n "${pid// }" ]] || continue
      kill -TERM "$pid" >/dev/null 2>&1 || true
    done <"$PID_FILE"
    sleep 0.5
    while IFS= read -r pid; do
      [[ -n "${pid// }" ]] || continue
      kill -KILL "$pid" >/dev/null 2>&1 || true
    done <"$PID_FILE"
  fi

  if ip netns list | awk '{print $1}' | grep -qx "$NS_NAME"; then
    for pid in $(ip netns pids "$NS_NAME" 2>/dev/null || true); do
      kill -TERM "$pid" >/dev/null 2>&1 || true
    done
    sleep 0.2
    if [[ "$KEEP_NS" != "1" ]]; then
      ip netns del "$NS_NAME" >/dev/null 2>&1 || true
    fi
  fi

  if [[ "$KEEP_NS" != "1" ]]; then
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

setup_netns() {
  ip netns del "$NS_NAME" >/dev/null 2>&1 || true
  ip link del "$HOST_IF" >/dev/null 2>&1 || true

  ip netns add "$NS_NAME"
  ip link add "$HOST_IF" type veth peer name "$PEER_IF"
  ip link set "$PEER_IF" netns "$NS_NAME"

  ip addr add "$HOST_IPV4" dev "$HOST_IF"
  ip link set "$HOST_IF" up

  ip netns exec "$NS_NAME" ip link set lo up
  ip netns exec "$NS_NAME" ip link set "$PEER_IF" up
  ip netns exec "$NS_NAME" ip addr add "$PEER_IPV4" dev "$PEER_IF"
  ip netns exec "$NS_NAME" ip route flush table "$TABLE" >/dev/null 2>&1 || true
}

launch_listeners() {
  : >"$PID_FILE"
  log "start listeners: count=$LISTENERS groups=$GROUP_MASK"
  for ((i = 1; i <= LISTENERS; i++)); do
    ip netns exec "$NS_NAME" "$BIN_SUB" --groups "$GROUP_MASK" --rcvbuf "$RCVBUF" \
      > /dev/null 2>>"$OUT_DIR/listener.stderr" &
    echo "$!" >>"$PID_FILE"
  done
}

verify_sockets() {
  ip netns exec "$NS_NAME" python3 - "$GROUP_MASK" <<'PY'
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

wait_for_listeners() {
  local start_ts
  local verified
  start_ts=$(date +%s)
  while true; do
    verified="$(verify_sockets)"
    log "listener sockets verified=$verified target=$LISTENERS"
    if [[ "$verified" == "$LISTENERS" ]]; then
      VERIFIED_SOCKETS="$verified"
      return 0
    fi
    if (( $(date +%s) - start_ts >= VERIFY_TIMEOUT_SEC )); then
      echo "listener sockets verify timeout: got $verified want $LISTENERS" >&2
      return 1
    fi
    sleep 1
  done
}

run_injector() {
  local oif
  local -a cmd
  oif="$(ip netns exec "$NS_NAME" cat "/sys/class/net/${PEER_IF}/ifindex")"

  cmd=(
    ip netns exec "$NS_NAME" "$BIN_INJ"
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
  "${cmd[@]}" | tee "$INJECT_LOG"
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

route_count_in_table() {
  local total=0
  local tab
  if [[ "$TABLE_MODE" == "per-thread" ]]; then
    for ((tab = TABLE; tab < TABLE + THREADS; tab++)); do
      total=$((total + $(ip netns exec "$NS_NAME" sh -lc "ip route show table $tab | wc -l")))
    done
    echo "$total"
    return 0
  fi
  ip netns exec "$NS_NAME" sh -lc "ip route show table $TABLE | wc -l"
}

write_meta() {
  local elapsed_s routes_sent routes_per_s batches_per_s send_errors recv_errors route_count verified
  elapsed_s="$(parse_metric "elapsed_s")"
  routes_sent="$(parse_metric "routes_sent")"
  routes_per_s="$(parse_metric "routes_per_s")"
  batches_per_s="$(parse_metric "batches_per_s")"
  send_errors="$(parse_metric "send_errors")"
  recv_errors="$(parse_metric "recv_errors")"
  route_count="$(route_count_in_table)"
  verified="${VERIFIED_SOCKETS:-0}"

  {
    echo "key,value"
    echo "ns_name,$NS_NAME"
    echo "listeners,$LISTENERS"
    echo "verified_sockets,$verified"
    echo "count,$COUNT"
    echo "threads,$THREADS"
    echo "batch,$BATCH"
    echo "table,$TABLE"
    echo "table_mode,$TABLE_MODE"
    echo "group_mask,$GROUP_MASK"
    echo "prefix,$PREFIX"
    echo "nexthop,$NEXTHOP"
    echo "ack,$ACK"
    echo "elapsed_s,$elapsed_s"
    echo "routes_sent,$routes_sent"
    echo "routes_per_s,$routes_per_s"
    echo "batches_per_s,$batches_per_s"
    echo "send_errors,$send_errors"
    echo "recv_errors,$recv_errors"
    echo "routes_in_table,$route_count"
  } >"$META_CSV"

  {
    echo "实验完成"
    echo "  netns:            $NS_NAME"
    echo "  listeners:        $LISTENERS"
    echo "  verified_sockets: $verified"
    echo "  routes_in_table:  $route_count"
    echo "  elapsed_s:        $elapsed_s"
    echo "  routes_sent:      $routes_sent"
    echo "  routes_per_s:     $routes_per_s"
    echo "  batches_per_s:    $batches_per_s"
    echo "  send_errors:      $send_errors"
    echo "  recv_errors:      $recv_errors"
    echo "  out_dir:          $OUT_DIR"
  } | tee -a "$SUMMARY_TXT"
}

: >"$SUMMARY_TXT"
ensure_bins
setup_netns
launch_listeners
wait_for_listeners
log "run injector: count=$COUNT threads=$THREADS batch=$BATCH table=$TABLE"
run_injector
write_meta
