#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_fig3a_single_ns_fib_latency.sh [OUT_DIR]

目的:
  Figure 3(a) 单 namespace 微基准。
  对每个 FIB size：
    1. 重建一个干净的 injector netns
    2. 预填固定数量的 IPv4 主机路由
    3. 启动 bpftrace 采集 fib_insert_alias
    4. 再注入一小段测量窗口
    5. 输出每个点的平均 fib_insert_alias 耗时

默认输出:
  OUT_DIR/summary.csv
  OUT_DIR/failed_points.csv
  OUT_DIR/progress.log
  OUT_DIR/fib_<size>/{prefill.log,measure.log,breakdown/...}

  环境变量:
    SWEEP_SIZES=1000,10000,100000,1000000
    REPEATS=1
  MEASURE_COUNT=10000
  PREFILL_THREADS=1
  PREFILL_BATCH=64
  MEASURE_THREADS=1
  MEASURE_BATCH=64
  TABLE=254
  PREFIX_MODE=host
    PREFILL_BASE_PREFIX=10.0.0.1/32
    MEASURE_BASE_PREFIX=11.0.0.1/32
    BREAKDOWN_FUNCS=fib_table_insert,fib_insert_alias
  BREAKDOWN_DURATION_SEC=30
  BREAKDOWN_ATTACH_TIMEOUT_SEC=60
  BREAKDOWN_STOP_GRACE_SEC=15
  BREAKDOWN_HARD_TIMEOUT_SEC=120
  BREAKDOWN_WAIT_START_SEC=30
  KEEP_NS=0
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
OUT_DIR="${1:-/tmp/fig3a_single_ns_fib_latency_$(date +%Y%m%d_%H%M%S)}"
BIN_INJ="${ROOT_DIR}/bin/netlink-injector"
BREAKDOWN_SCRIPT="${ROOT_DIR}/scripts/measurements/run_rtnl_mutex_cs_breakdown.sh"

SWEEP_SIZES="${SWEEP_SIZES:-1000,10000,100000,1000000}"
REPEATS="${REPEATS:-1}"
MEASURE_COUNT="${MEASURE_COUNT:-10000}"
PREFILL_THREADS="${PREFILL_THREADS:-1}"
PREFILL_BATCH="${PREFILL_BATCH:-64}"
MEASURE_THREADS="${MEASURE_THREADS:-1}"
MEASURE_BATCH="${MEASURE_BATCH:-64}"
TABLE="${TABLE:-254}"
PREFIX_MODE="${PREFIX_MODE:-host}"
PREFILL_BASE_PREFIX="${PREFILL_BASE_PREFIX:-10.0.0.1/32}"
MEASURE_BASE_PREFIX="${MEASURE_BASE_PREFIX:-11.0.0.1/32}"
BREAKDOWN_FUNCS="${BREAKDOWN_FUNCS:-fib_table_insert,fib_insert_alias}"
BREAKDOWN_DURATION_SEC="${BREAKDOWN_DURATION_SEC:-30}"
BREAKDOWN_ATTACH_TIMEOUT_SEC="${BREAKDOWN_ATTACH_TIMEOUT_SEC:-60}"
BREAKDOWN_STOP_GRACE_SEC="${BREAKDOWN_STOP_GRACE_SEC:-15}"
BREAKDOWN_HARD_TIMEOUT_SEC="${BREAKDOWN_HARD_TIMEOUT_SEC:-120}"
BREAKDOWN_WAIT_START_SEC="${BREAKDOWN_WAIT_START_SEC:-30}"
KEEP_NS="${KEEP_NS:-0}"

INJECT_NS="${INJECT_NS:-fig3a0}"
HOST_IF="${HOST_IF:-fig3a-h0}"
PEER_IF="${PEER_IF:-fig3a-n0}"
HOST_IPV4="${HOST_IPV4:-192.0.2.1/24}"
PEER_IPV4="${PEER_IPV4:-192.0.2.2/24}"

SUMMARY_CSV="$OUT_DIR/summary.csv"
FAILED_CSV="$OUT_DIR/failed_points.csv"
PROGRESS_LOG="$OUT_DIR/progress.log"

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "缺少命令: $1" >&2
    exit 2
  }
}

for cmd in ip make python3 awk grep sed; do
  need_cmd "$cmd"
done

if ! command -v bpftrace >/dev/null 2>&1; then
  echo "缺少命令: bpftrace" >&2
  exit 2
fi

for v in REPEATS MEASURE_COUNT PREFILL_THREADS PREFILL_BATCH MEASURE_THREADS MEASURE_BATCH TABLE \
         BREAKDOWN_DURATION_SEC BREAKDOWN_ATTACH_TIMEOUT_SEC BREAKDOWN_STOP_GRACE_SEC \
         BREAKDOWN_HARD_TIMEOUT_SEC BREAKDOWN_WAIT_START_SEC; do
  if ! [[ "${!v}" =~ ^[0-9]+$ ]]; then
    echo "非法整数参数: $v=${!v}" >&2
    exit 2
  fi
done

if [[ "$PREFIX_MODE" != "host" ]]; then
  echo "当前 runner 仅支持 PREFIX_MODE=host，以保证大规模 FIB size 下前缀唯一" >&2
  exit 2
fi

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$PROGRESS_LOG"
}

restore_output_owner() {
  if [[ ! -d "$OUT_DIR" ]]; then
    return 0
  fi
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    chown -R "${SUDO_USER}:${SUDO_USER}" "$OUT_DIR" >/dev/null 2>&1 || true
  fi
  chmod -R u+rwX,go+rX "$OUT_DIR" >/dev/null 2>&1 || true
}

ensure_bins() {
  if [[ ! -x "$BIN_INJ" ]]; then
    log "build netlink-injector"
    make -C "$ROOT_DIR/tools/netlink_injector" build >/dev/null
  fi
}

cleanup_ns() {
  ip netns del "$INJECT_NS" >/dev/null 2>&1 || true
  ip link del "$HOST_IF" >/dev/null 2>&1 || true
}

finalize() {
  if [[ "$KEEP_NS" != "1" ]]; then
    cleanup_ns
  fi
  restore_output_owner
}
trap finalize EXIT

setup_ns() {
  cleanup_ns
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

get_peer_ifindex() {
  ip netns exec "$INJECT_NS" ip -o link show dev "$PEER_IF" | awk -F': ' 'NR == 1 {print $1}'
}

check_prefix_layout() {
  local fib_size="$1"
  python3 - "$PREFILL_BASE_PREFIX" "$fib_size" "$MEASURE_BASE_PREFIX" "$MEASURE_COUNT" <<'PY'
import ipaddress
import sys

prefill = ipaddress.ip_interface(sys.argv[1])
prefill_count = int(sys.argv[2])
measure = ipaddress.ip_interface(sys.argv[3])
measure_count = int(sys.argv[4])

prefill_start = int(prefill.ip)
prefill_end = prefill_start + max(prefill_count - 1, 0)
measure_start = int(measure.ip)
measure_end = measure_start + max(measure_count - 1, 0)

overlap = not (prefill_end < measure_start or measure_end < prefill_start)
if overlap:
    raise SystemExit(
        f"prefix ranges overlap: prefill=[{prefill.ip},{ipaddress.IPv4Address(prefill_end)}] "
        f"measure=[{measure.ip},{ipaddress.IPv4Address(measure_end)}]"
    )
PY
}

wait_for_breakdown_start() {
  local raw_path="$1"
  local breakdown_pid="$2"
  local timeout_sec="$3"
  local waited=0

  while (( waited < timeout_sec )); do
    if [[ -f "$raw_path" ]] && grep -q '^RTNL_MUTEX_CS_BREAKDOWN_START$' "$raw_path" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$breakdown_pid" >/dev/null 2>&1; then
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

write_summary_row() {
  local point_summary="$1"
  local breakdown_csv="$2"
  local measure_log="$3"
  local fib_size="$4"
  local point_dir="$5"
  local repeat="$6"

  python3 - "$point_summary" "$breakdown_csv" "$measure_log" "$fib_size" "$repeat" "$MEASURE_COUNT" \
    "$PREFILL_THREADS" "$PREFILL_BATCH" "$MEASURE_THREADS" "$MEASURE_BATCH" "$TABLE" \
    "$BREAKDOWN_FUNCS" "$PREFILL_BASE_PREFIX" "$MEASURE_BASE_PREFIX" "$point_dir" <<'PY'
import csv
import pathlib
import re
import sys

(
    out_path,
    breakdown_csv,
    measure_log,
    fib_size,
    repeat,
    measure_count,
    prefill_threads,
    prefill_batch,
    measure_threads,
    measure_batch,
    table,
    funcs,
    prefill_base_prefix,
    measure_base_prefix,
    point_dir,
) = sys.argv[1:16]

rows = {}
with open(breakdown_csv, "r", encoding="utf-8", newline="") as fh:
    for row in csv.DictReader(fh):
        rows[row["func"]] = row

fib_table = rows.get("fib_table_insert", {})
fib_table_insert_count = int(fib_table.get("count", "0") or "0")
avg_fib_table_insert_us = (float(fib_table.get("avg_ns", "0") or "0") / 1000.0)

fib = rows.get("fib_insert_alias", {})
fib_insert_count = int(fib.get("count", "0") or "0")
avg_fib_insert_alias_us = (float(fib.get("avg_ns", "0") or "0") / 1000.0)

avg_selected_total_us = sum(float(row.get("avg_ns", "0") or "0") for row in rows.values()) / 1000.0

measure_text = pathlib.Path(measure_log).read_text(encoding="utf-8", errors="replace")
elapsed_match = re.search(r"^\s*elapsed_s:\s+([0-9.]+)\s*$", measure_text, re.MULTILINE)
rps_match = re.search(r"^\s*routes_per_s:\s+([0-9.]+)\s*$", measure_text, re.MULTILINE)
send_err_match = re.search(r"^\s*send_errors:\s+([0-9]+)\s*$", measure_text, re.MULTILINE)
recv_err_match = re.search(r"^\s*recv_errors:\s+([0-9]+)\s*$", measure_text, re.MULTILINE)

measure_elapsed_s = float(elapsed_match.group(1)) if elapsed_match else 0.0
measure_routes_per_s = float(rps_match.group(1)) if rps_match else 0.0
send_errors = int(send_err_match.group(1)) if send_err_match else 0
recv_errors = int(recv_err_match.group(1)) if recv_err_match else 0

capture_status = "ok"
if send_errors > 0 or recv_errors > 0:
    capture_status = "injector_error"
elif "fib_table_insert" in rows and fib_table_insert_count < int(measure_count):
    capture_status = "partial"
elif "fib_insert_alias" in rows and fib_insert_count < int(measure_count):
    capture_status = "partial"

with open(out_path, "w", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow(
        [
            "repeat",
            "fib_size",
            "prefill_routes",
            "measure_routes",
            "prefill_threads",
            "prefill_batch",
            "measure_threads",
            "measure_batch",
            "table",
            "target_comm",
            "funcs",
            "prefill_base_prefix",
            "measure_base_prefix",
            "fib_table_insert_count",
            "avg_fib_table_insert_us",
            "fib_insert_count",
            "avg_fib_insert_alias_us",
            "avg_selected_total_us",
            "measure_elapsed_s",
            "measure_routes_per_s",
            "capture_status",
            "out_dir",
        ]
    )
    writer.writerow(
        [
            repeat,
            fib_size,
            fib_size,
            measure_count,
            prefill_threads,
            prefill_batch,
            measure_threads,
            measure_batch,
            table,
            "netlink-injector",
            funcs,
            prefill_base_prefix,
            measure_base_prefix,
            fib_table_insert_count,
            f"{avg_fib_table_insert_us:.3f}",
            fib_insert_count,
            f"{avg_fib_insert_alias_us:.3f}",
            f"{avg_selected_total_us:.3f}",
            f"{measure_elapsed_s:.6f}",
            f"{measure_routes_per_s:.2f}",
            capture_status,
            point_dir,
        ]
    )
PY
}

append_point_summary() {
  local point_summary="$1"
  python3 - "$SUMMARY_CSV" "$point_summary" <<'PY'
import csv
import sys

root_csv, point_csv = sys.argv[1:3]
with open(point_csv, "r", encoding="utf-8", newline="") as fh:
    row = next(csv.DictReader(fh))
with open(root_csv, "a", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow(
        [
            row["repeat"],
            row["fib_size"],
            row["prefill_routes"],
            row["measure_routes"],
            row["prefill_threads"],
            row["prefill_batch"],
            row["measure_threads"],
            row["measure_batch"],
            row["table"],
            row["target_comm"],
            row["funcs"],
            row["prefill_base_prefix"],
            row["measure_base_prefix"],
            row["fib_table_insert_count"],
            row["avg_fib_table_insert_us"],
            row["fib_insert_count"],
            row["avg_fib_insert_alias_us"],
            row["avg_selected_total_us"],
            row["measure_elapsed_s"],
            row["measure_routes_per_s"],
            row["capture_status"],
            row["out_dir"],
        ]
    )
PY
}

run_point() {
  local repeat="$1"
  local fib_size="$2"
  local point_dir=""
  local breakdown_dir=""
  local prefill_log=""
  local measure_log=""
  local point_summary=""
  local ifindex=""
  local breakdown_pid=""
  local raw_path=""

  printf -v point_dir "%s/repeat_%02d/fib_%s" "$OUT_DIR" "$repeat" "$fib_size"
  breakdown_dir="$point_dir/breakdown"
  prefill_log="$point_dir/prefill.log"
  measure_log="$point_dir/measure.log"
  point_summary="$point_dir/meta.csv"
  raw_path="$breakdown_dir/raw.txt"

  mkdir -p "$point_dir"
  log "repeat=${repeat} point fib_size=${fib_size}: reset namespace"
  setup_ns
  ifindex="$(get_peer_ifindex)"
  if [[ -z "$ifindex" ]]; then
    echo "${repeat},${fib_size},missing_ifindex,${point_dir}" >>"$FAILED_CSV"
    return 1
  fi

  if (( fib_size > 0 )); then
    log "repeat=${repeat} point fib_size=${fib_size}: prefill ${fib_size} routes from ${PREFILL_BASE_PREFIX}"
    ip netns exec "$INJECT_NS" "$BIN_INJ" \
      --mode add \
      --count "$fib_size" \
      --threads "$PREFILL_THREADS" \
      --batch "$PREFILL_BATCH" \
      --table "$TABLE" \
      --table-mode shared \
      --base-prefix "$PREFILL_BASE_PREFIX" \
      --prefix-mode "$PREFIX_MODE" \
      --oif "$ifindex" \
      >"$prefill_log" 2>&1
  else
    : >"$prefill_log"
  fi

  mkdir -p "$breakdown_dir"

  log "repeat=${repeat} point fib_size=${fib_size}: attach breakdown funcs=${BREAKDOWN_FUNCS}"
  env \
    ATTACH_TIMEOUT_SEC="$BREAKDOWN_ATTACH_TIMEOUT_SEC" \
    STOP_GRACE_SEC="$BREAKDOWN_STOP_GRACE_SEC" \
    HARD_TIMEOUT_SEC="$BREAKDOWN_HARD_TIMEOUT_SEC" \
    ENABLE_HIST=0 \
    "$BREAKDOWN_SCRIPT" \
    "$BREAKDOWN_DURATION_SEC" \
    "$breakdown_dir" \
    "netlink-injector" \
    "$BREAKDOWN_FUNCS" \
    >"$point_dir/breakdown.stdout.log" 2>"$point_dir/breakdown.stderr.log" &
  breakdown_pid="$!"

  if ! wait_for_breakdown_start "$raw_path" "$breakdown_pid" "$BREAKDOWN_WAIT_START_SEC"; then
    wait "$breakdown_pid" || true
    echo "${repeat},${fib_size},breakdown_attach_failed,${point_dir}" >>"$FAILED_CSV"
    return 1
  fi

  log "repeat=${repeat} point fib_size=${fib_size}: measure ${MEASURE_COUNT} routes from ${MEASURE_BASE_PREFIX}"
  if ! ip netns exec "$INJECT_NS" "$BIN_INJ" \
    --mode add \
    --count "$MEASURE_COUNT" \
    --threads "$MEASURE_THREADS" \
    --batch "$MEASURE_BATCH" \
    --table "$TABLE" \
    --table-mode shared \
    --base-prefix "$MEASURE_BASE_PREFIX" \
    --prefix-mode "$PREFIX_MODE" \
    --oif "$ifindex" \
    >"$measure_log" 2>&1; then
    wait "$breakdown_pid" || true
    echo "${repeat},${fib_size},measure_inject_failed,${point_dir}" >>"$FAILED_CSV"
    return 1
  fi

  if ! wait "$breakdown_pid"; then
    echo "${repeat},${fib_size},breakdown_capture_failed,${point_dir}" >>"$FAILED_CSV"
    return 1
  fi

  if [[ ! -f "$breakdown_dir/summary.csv" ]]; then
    echo "${repeat},${fib_size},missing_breakdown_summary,${point_dir}" >>"$FAILED_CSV"
    return 1
  fi

  write_summary_row "$point_summary" "$breakdown_dir/summary.csv" "$measure_log" "$fib_size" "$point_dir" "$repeat"
  append_point_summary "$point_summary"
  log "repeat=${repeat} point fib_size=${fib_size}: done"
  return 0
}

ensure_bins
mkdir -p "$OUT_DIR"

cat >"$SUMMARY_CSV" <<'EOF'
repeat,fib_size,prefill_routes,measure_routes,prefill_threads,prefill_batch,measure_threads,measure_batch,table,target_comm,funcs,prefill_base_prefix,measure_base_prefix,fib_table_insert_count,avg_fib_table_insert_us,fib_insert_count,avg_fib_insert_alias_us,avg_selected_total_us,measure_elapsed_s,measure_routes_per_s,capture_status,out_dir
EOF

cat >"$FAILED_CSV" <<'EOF'
repeat,fib_size,reason,out_dir
EOF

log "out_dir=$OUT_DIR"
log "sweep_sizes=$SWEEP_SIZES repeats=$REPEATS measure_count=$MEASURE_COUNT"

IFS=',' read -r -a sizes <<<"$SWEEP_SIZES"
for fib_size in "${sizes[@]}"; do
  fib_size="${fib_size// }"
  [[ -z "$fib_size" ]] && continue
  if ! [[ "$fib_size" =~ ^[0-9]+$ ]]; then
    echo "非法 FIB size: $fib_size" >&2
    exit 2
  fi
  check_prefix_layout "$fib_size"
done

for ((repeat = 1; repeat <= REPEATS; repeat++)); do
  for fib_size in "${sizes[@]}"; do
    fib_size="${fib_size// }"
    [[ -z "$fib_size" ]] && continue
    if ! run_point "$repeat" "$fib_size"; then
      log "repeat=${repeat} point fib_size=${fib_size}: failed"
    fi
  done
done

log "fig3a single-netns sweep complete"
