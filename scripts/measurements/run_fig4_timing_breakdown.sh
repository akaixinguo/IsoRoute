 #!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_fig4_timing_breakdown.sh [options]

默认设计（论文 Fig.4）:
  - listener 点: 0,500,1000,1584,2000,2500,3000
  - 工作负载: run_netlink_cross_netns_listener_bench.sh
  - injector 配置: THREADS=1, BATCH=64
  - 注入路由数: 1,000,000
  - 采样脚本: run_rtnl_mutex_cs_breakdown.sh
  - 目标进程: netlink-injector
  - 函数集: fib_insert_alias,netlink_broadcast_filtered

选项:
  --root PATH          输出根目录（默认 /tmp/fig4_timing_breakdown_<ts>）
  --listeners LIST     逗号分隔 listener 点（默认 0,500,1000,1584,2000,2500,3000）
  --count N            注入路由数（默认 1000000）
  --threads N          injector 线程数（默认 1）
  --batch N            injector batch 大小（默认 64）
  --duration-sec N     breakdown 采样时长（默认 120）
  --target-comm LIST   breakdown 目标 comm（默认 netlink-injector）
  --funcs VALUE        breakdown 函数预设/列表（默认 fib_insert_alias,netlink_broadcast_filtered）
  --verify-timeout-sec N listener 就绪等待超时（默认 900）
  --pre-inject-timeout-sec N pre-inject gate 超时（默认 180）
  --fib-proto VALUE    bench 内部元数据记录用协议过滤（默认 static）
  --breakdown-timeout-sec N breakdown 子进程总超时（默认 duration+180）
  -h, --help

输出:
  ROOT/progress.log
  ROOT/summary.csv
  ROOT/failed_points.csv
  ROOT/l<listeners>/
    meta.csv
    injector.log
    summary.txt
    breakdown.status
    breakdown/
      summary.csv
      hist.csv
      symbols.csv
      raw.txt
EOF
  exit 0
}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

RUN_BENCH_SCRIPT="$SCRIPT_DIR/run_netlink_cross_netns_listener_bench.sh"
BREAKDOWN_SCRIPT="$SCRIPT_DIR/run_rtnl_mutex_cs_breakdown.sh"

ROOT="/tmp/fig4_timing_breakdown_$(date +%Y%m%d_%H%M%S)"
LISTENER_LIST="0,500,1000,1584,2000,2500,3000"
COUNT=1000000
THREADS=1
BATCH=64
DURATION_SEC=120
TARGET_COMM="netlink-injector"
FUNCS="fib_insert_alias,netlink_broadcast_filtered"
VERIFY_TIMEOUT_SEC=900
PRE_INJECT_TIMEOUT_SEC=180
FIB_PROTO="static"
BREAKDOWN_TIMEOUT_SEC=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --listeners) LISTENER_LIST=$2; shift 2 ;;
    --count) COUNT=$2; shift 2 ;;
    --threads) THREADS=$2; shift 2 ;;
    --batch) BATCH=$2; shift 2 ;;
    --duration-sec) DURATION_SEC=$2; shift 2 ;;
    --target-comm) TARGET_COMM=$2; shift 2 ;;
    --funcs) FUNCS=$2; shift 2 ;;
    --verify-timeout-sec) VERIFY_TIMEOUT_SEC=$2; shift 2 ;;
    --pre-inject-timeout-sec) PRE_INJECT_TIMEOUT_SEC=$2; shift 2 ;;
    --fib-proto) FIB_PROTO=$2; shift 2 ;;
    --breakdown-timeout-sec) BREAKDOWN_TIMEOUT_SEC=$2; shift 2 ;;
    -h|--help) usage ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

command -v bpftrace >/dev/null 2>&1 || { echo "缺少 bpftrace" >&2; exit 1; }

[[ ${ROOT:0:1} == "/" ]] || { echo "--root must be absolute path" >&2; exit 1; }
[[ "$COUNT" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ "$THREADS" =~ ^[0-9]+$ ]] || { echo "--threads must be integer" >&2; exit 1; }
[[ "$BATCH" =~ ^[0-9]+$ ]] || { echo "--batch must be integer" >&2; exit 1; }
[[ "$DURATION_SEC" =~ ^[0-9]+$ ]] || { echo "--duration-sec must be integer" >&2; exit 1; }
[[ "$VERIFY_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || { echo "--verify-timeout-sec must be integer" >&2; exit 1; }
[[ "$PRE_INJECT_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || { echo "--pre-inject-timeout-sec must be integer" >&2; exit 1; }
[[ "$BREAKDOWN_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || { echo "--breakdown-timeout-sec must be integer" >&2; exit 1; }

if (( BREAKDOWN_TIMEOUT_SEC == 0 )); then
  BREAKDOWN_TIMEOUT_SEC=$((DURATION_SEC + 180))
fi

IFS=',' read -r -a LISTENERS_ARR <<<"$LISTENER_LIST"
[[ ${#LISTENERS_ARR[@]} -gt 0 ]] || { echo "No listener points provided" >&2; exit 1; }

mkdir -p "$ROOT"
LOG="$ROOT/progress.log"
SUMMARY_CSV="$ROOT/summary.csv"
FAILED_CSV="$ROOT/failed_points.csv"
printf 'listeners,count,threads,batch,target_comm,funcs,route_count,fib_rps,avg_rtnl_mutex_wait_us,avg_fib_insert_alias_us,avg_netlink_broadcast_us,avg_selected_total_us,out_dir\n' >"$SUMMARY_CSV"
printf 'listeners,reason,out_dir\n' >"$FAILED_CSV"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"
}

wait_for_breakdown_start() {
  local out_dir="$1"
  local pid="$2"
  local raw="$out_dir/raw.txt"
  local i
  for i in $(seq 1 90); do
    if grep -q 'RTNL_MUTEX_CS_BREAKDOWN_START' "$raw" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    sleep 1
  done
  return 1
}

wait_for_ready_file() {
  local ready_file="$1"
  local bench_pid="$2"
  local i
  for i in $(seq 1 1800); do
    if [[ -e "$ready_file" ]]; then
      return 0
    fi
    if ! kill -0 "$bench_pid" 2>/dev/null; then
      return 1
    fi
    sleep 1
  done
  return 1
}

wait_pid_with_timeout() {
  local pid="$1"
  local timeout_sec="$2"
  local end_sec=$((SECONDS + timeout_sec))
  while kill -0 "$pid" 2>/dev/null; do
    if (( SECONDS >= end_sec )); then
      return 1
    fi
    sleep 1
  done
  return 0
}

record_failure() {
  local listeners="$1"
  local out_dir="$2"
  local reason="$3"
  printf 'status=failed\nreason=%s\n' "$reason" >"$out_dir/breakdown.status"
  printf '%s,%s,%s\n' "$listeners" "$reason" "$out_dir" >>"$FAILED_CSV"
  log "listeners=$listeners breakdown skipped reason=$reason"
}

write_summary_row() {
  local listeners="$1"
  local out_size="$2"
  python3 - "$listeners" "$COUNT" "$THREADS" "$BATCH" "$TARGET_COMM" "$FUNCS" "$out_size/breakdown/summary.csv" "$out_size/breakdown/raw.txt" "$out_size/meta.csv" "$SUMMARY_CSV" <<'PY'
import csv
import re
import sys

listeners = int(sys.argv[1])
count = int(sys.argv[2])
threads = int(sys.argv[3])
batch = int(sys.argv[4])
target_comm = sys.argv[5]
funcs = sys.argv[6]
summary_path = sys.argv[7]
raw_path = sys.argv[8]
meta_path = sys.argv[9]
out_csv_path = sys.argv[10]

rows = {}
with open(summary_path, "r", encoding="utf-8", newline="") as fh:
    reader = csv.DictReader(fh)
    for row in reader:
        rows[row["func"]] = row

meta = {}
with open(meta_path, "r", encoding="utf-8", newline="") as fh:
    reader = csv.reader(fh)
    next(reader, None)
    for row in reader:
        if len(row) == 2:
            meta[row[0]] = row[1]

raw_text = ""
with open(raw_path, "r", encoding="utf-8", errors="replace") as fh:
    raw_text = fh.read()

def parse_float(text: str) -> float:
    if text is None:
        return 0.0
    text = text.strip()
    if not text:
        return 0.0
    return float(text)

def sum_ns(*names: str) -> float:
    total = 0.0
    for name in names:
      if name in rows:
        total += float(rows[name]["sum_ns"])
    return total

route_count = int(float(rows.get("fib_insert_alias", {}).get("count", rows.get("fib_table_insert", {}).get("count", "0"))))
if route_count <= 0:
    route_count = 1

rtnl_wait_match = re.search(r"RTNL_MUTEX_WAIT_TOTAL,([0-9]+),([0-9]+)", raw_text)
rtnl_wait_sum_ns = float(rtnl_wait_match.group(2)) if rtnl_wait_match else 0.0
fib_insert_alias = sum_ns("fib_insert_alias")
netlink_broadcast = sum_ns("netlink_broadcast_filtered")

def per_route_us(total_ns: float) -> float:
    return total_ns / route_count / 1000.0

rtnl_mutex_wait_us = per_route_us(rtnl_wait_sum_ns)
fib_insert_alias_us = per_route_us(fib_insert_alias)
netlink_broadcast_us = per_route_us(netlink_broadcast)
selected_total_us = rtnl_mutex_wait_us + fib_insert_alias_us + netlink_broadcast_us

with open(out_csv_path, "a", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow(
        [
            listeners,
            count,
            threads,
            batch,
            target_comm,
            funcs,
            route_count,
            f"{parse_float(meta.get('fib_rps', '0')):.2f}",
            f"{rtnl_mutex_wait_us:.3f}",
            f"{fib_insert_alias_us:.3f}",
            f"{netlink_broadcast_us:.3f}",
            f"{selected_total_us:.3f}",
            summary_path.rsplit('/', 1)[0],
        ]
    )
PY
}

for listeners in "${LISTENERS_ARR[@]}"; do
  out_size="$ROOT/l${listeners}"
  mkdir -p "$out_size"
  ready_file="$out_size/pre_inject.ready"
  wait_file="$out_size/pre_inject.go"
  rm -f "$ready_file" "$wait_file"

  log "listeners=$listeners bench start"
  env \
    LISTENERS="$listeners" \
    COUNT="$COUNT" \
    THREADS="$THREADS" \
    BATCH="$BATCH" \
    VERIFY_TIMEOUT_SEC="$VERIFY_TIMEOUT_SEC" \
    FIB_PROBE=0 \
    FIB_PROTO="$FIB_PROTO" \
    PRE_INJECT_READY_FILE="$ready_file" \
    PRE_INJECT_WAIT_FILE="$wait_file" \
    PRE_INJECT_TIMEOUT_SEC="$PRE_INJECT_TIMEOUT_SEC" \
    bash "$RUN_BENCH_SCRIPT" "$out_size" \
    >"$out_size/bench.stdout" 2>"$out_size/bench.stderr" &
  bench_pid=$!

  if ! wait_for_ready_file "$ready_file" "$bench_pid"; then
    log "listeners=$listeners ready gate failed"
    wait "$bench_pid" || true
    exit 1
  fi

  log "listeners=$listeners breakdown start"
  ATTACH_TIMEOUT_SEC=60 \
    STOP_GRACE_SEC=10 \
    HARD_TIMEOUT_SEC="$BREAKDOWN_TIMEOUT_SEC" \
    ENABLE_HIST=0 \
    bash "$BREAKDOWN_SCRIPT" "$DURATION_SEC" "$out_size/breakdown" "$TARGET_COMM" "$FUNCS" \
    >"$out_size/breakdown.stdout" 2>"$out_size/breakdown.stderr" &
  breakdown_pid=$!

  if ! wait_for_breakdown_start "$out_size/breakdown" "$breakdown_pid"; then
    log "listeners=$listeners breakdown failed to start"
    wait "$bench_pid" || true
    kill -TERM "$breakdown_pid" 2>/dev/null || true
    record_failure "$listeners" "$out_size" "breakdown_start_failed"
    continue
  fi

  : >"$wait_file"
  log "listeners=$listeners injector released"

  wait "$bench_pid"
  log "listeners=$listeners bench done"

  if ! wait_pid_with_timeout "$breakdown_pid" "$BREAKDOWN_TIMEOUT_SEC"; then
    kill -TERM "$breakdown_pid" 2>/dev/null || true
    sleep 2
    kill -KILL "$breakdown_pid" 2>/dev/null || true
    record_failure "$listeners" "$out_size" "breakdown_timeout"
    continue
  fi

  if ! wait "$breakdown_pid"; then
    record_failure "$listeners" "$out_size" "breakdown_exit_nonzero"
    continue
  fi
  log "listeners=$listeners breakdown done"

  if [[ ! -s "$out_size/breakdown/summary.csv" ]] || [[ "$(wc -l < "$out_size/breakdown/summary.csv")" -le 1 ]]; then
    record_failure "$listeners" "$out_size" "breakdown_summary_empty"
    continue
  fi

  if ! write_summary_row "$listeners" "$out_size"; then
    record_failure "$listeners" "$out_size" "summary_row_failed"
    continue
  fi

  printf 'status=ok\n' >"$out_size/breakdown.status"
done

log "fig4 timing breakdown complete root=$ROOT"
