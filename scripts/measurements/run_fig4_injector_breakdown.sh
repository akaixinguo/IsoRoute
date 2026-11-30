#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_fig4_injector_breakdown.sh [options]

目的:
  固定 listeners=0，沿 injector 并发度做 breakdown，
  用于解释 Figure 3(b) 中“aggregate throughput 先下降、后平台化”的原因。

默认设计:
  - injector 点: 1,2,4,8,16,32,64,128
  - listeners: 0
  - batch: 64
  - count: 1,000,000
  - target comm: netlink-injector
  - funcs: fib_insert_alias,netlink_broadcast_filtered

选项:
  --root PATH             输出根目录（默认 /tmp/fig4_injector_breakdown_<ts>）
  --threads LIST          逗号分隔 injector 点（默认 1,2,4,8,16,32,64,128）
  --injector-mode VALUE   threads|processes（默认 threads）
  --threads-per-process N 进程模式下每个 injector 进程内部线程数（默认 1）
  --count-mode VALUE      total|per-process（默认 total）
  --listeners N           listener 数量（默认 0）
  --count N               注入路由数（默认 1000000）
  --batch N               injector batch 大小（默认 64）
  --duration-sec N        breakdown 采样时长；0 表示跟随 bench 直到结束（默认 0）
  --target-comm LIST      breakdown 目标 comm（默认 netlink-injector）
  --funcs VALUE           breakdown 函数预设/列表（默认 fib_insert_alias,netlink_broadcast_filtered）
  --verify-timeout-sec N  listener 就绪等待超时（默认 30）
  --pre-inject-timeout-sec N pre-inject gate 超时（默认 180）
  --fib-proto VALUE       bench 内部元数据记录用协议过滤（默认 static）
  --breakdown-timeout-sec N breakdown 子进程总超时（默认 duration+180）
  -h, --help
EOF
  exit 0
}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
RUN_BENCH_SCRIPT="$SCRIPT_DIR/run_netlink_cross_netns_listener_bench.sh"
BREAKDOWN_SCRIPT="$SCRIPT_DIR/run_rtnl_mutex_cs_breakdown.sh"

ROOT="/tmp/fig4_injector_breakdown_$(date +%Y%m%d_%H%M%S)"
THREAD_LIST="1,2,4,8,16,32,64,128"
LISTENERS=0
COUNT=1000000
BATCH=64
DURATION_SEC=0
TARGET_COMM="netlink-injector"
FUNCS="fib_insert_alias,netlink_broadcast_filtered"
VERIFY_TIMEOUT_SEC=30
PRE_INJECT_TIMEOUT_SEC=180
FIB_PROTO="static"
BREAKDOWN_TIMEOUT_SEC=0
INJECTOR_MODE="threads"
THREADS_PER_PROCESS=1
COUNT_MODE="total"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --threads) THREAD_LIST=$2; shift 2 ;;
    --injector-mode) INJECTOR_MODE=$2; shift 2 ;;
    --threads-per-process) THREADS_PER_PROCESS=$2; shift 2 ;;
    --count-mode) COUNT_MODE=$2; shift 2 ;;
    --listeners) LISTENERS=$2; shift 2 ;;
    --count) COUNT=$2; shift 2 ;;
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
[[ "$LISTENERS" =~ ^[0-9]+$ ]] || { echo "--listeners must be integer" >&2; exit 1; }
[[ "$COUNT" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ "$BATCH" =~ ^[0-9]+$ ]] || { echo "--batch must be integer" >&2; exit 1; }
[[ "$DURATION_SEC" =~ ^[0-9]+$ ]] || { echo "--duration-sec must be integer" >&2; exit 1; }
[[ "$VERIFY_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || { echo "--verify-timeout-sec must be integer" >&2; exit 1; }
[[ "$PRE_INJECT_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || { echo "--pre-inject-timeout-sec must be integer" >&2; exit 1; }
[[ "$BREAKDOWN_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || { echo "--breakdown-timeout-sec must be integer" >&2; exit 1; }
[[ "$THREADS_PER_PROCESS" =~ ^[0-9]+$ ]] || { echo "--threads-per-process must be integer" >&2; exit 1; }
[[ "$INJECTOR_MODE" == "threads" || "$INJECTOR_MODE" == "processes" ]] || { echo "--injector-mode must be threads or processes" >&2; exit 1; }
[[ "$COUNT_MODE" == "total" || "$COUNT_MODE" == "per-process" ]] || { echo "--count-mode must be total or per-process" >&2; exit 1; }

if (( BREAKDOWN_TIMEOUT_SEC == 0 )); then
  if (( DURATION_SEC == 0 )); then
    BREAKDOWN_TIMEOUT_SEC=900
  else
    BREAKDOWN_TIMEOUT_SEC=$((DURATION_SEC + 180))
  fi
fi

IFS=',' read -r -a THREADS_ARR <<<"$THREAD_LIST"
[[ ${#THREADS_ARR[@]} -gt 0 ]] || { echo "No thread points provided" >&2; exit 1; }

mkdir -p "$ROOT"
LOG="$ROOT/progress.log"
SUMMARY_CSV="$ROOT/summary.csv"
FAILED_CSV="$ROOT/failed_points.csv"
printf 'threads,listeners,configured_count,count_mode,total_target_count,batch,target_comm,funcs,route_count,fib_rps,avg_rtnl_mutex_wait_us,avg_fib_insert_alias_us,avg_netlink_broadcast_us,avg_selected_total_us,out_dir\n' >"$SUMMARY_CSV"
printf 'threads,reason,out_dir\n' >"$FAILED_CSV"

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
  while true; do
    if [[ -e "$ready_file" ]]; then
      return 0
    fi
    if ! kill -0 "$bench_pid" 2>/dev/null; then
      return 1
    fi
    sleep 1
  done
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
  local threads="$1"
  local out_dir="$2"
  local reason="$3"
  printf 'status=failed\nreason=%s\n' "$reason" >"$out_dir/breakdown.status"
  printf '%s,%s,%s\n' "$threads" "$reason" "$out_dir" >>"$FAILED_CSV"
  log "threads=$threads breakdown skipped reason=$reason"
}

write_summary_row() {
  local threads="$1"
  local out_dir="$2"
  python3 - "$threads" "$LISTENERS" "$COUNT" "$COUNT_MODE" "$BATCH" "$TARGET_COMM" "$FUNCS" "$out_dir" "$out_dir/breakdown/summary.csv" "$out_dir/breakdown/raw.txt" "$out_dir/meta.csv" "$SUMMARY_CSV" <<'PY'
import csv
import re
import sys

threads = int(sys.argv[1])
listeners = int(sys.argv[2])
configured_count = int(sys.argv[3])
count_mode = sys.argv[4]
batch = int(sys.argv[5])
target_comm = sys.argv[6]
funcs = sys.argv[7]
out_dir = sys.argv[8]
summary_path = sys.argv[9]
raw_path = sys.argv[10]
meta_path = sys.argv[11]
out_csv_path = sys.argv[12]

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

raw_text = open(raw_path, "r", encoding="utf-8", errors="replace").read()
rtnl_wait_match = re.search(r"RTNL_MUTEX_WAIT_TOTAL,([0-9]+),([0-9]+)", raw_text)
rtnl_wait_count = int(rtnl_wait_match.group(1)) if rtnl_wait_match else 0
rtnl_wait_sum_ns = float(rtnl_wait_match.group(2)) if rtnl_wait_match else 0.0

route_count = int(float(rows.get("fib_insert_alias", {}).get("count", "0")))
if route_count <= 0:
    route_count = 1

def row_count(name: str) -> int:
    if name not in rows:
        return 0
    return int(float(rows[name].get("count", "0") or 0.0))

def sum_ns(name: str) -> float:
    if name not in rows:
        return 0.0
    return float(rows[name]["sum_ns"])

def avg_us(total_ns: float, count: int) -> float:
    if count <= 0:
        return 0.0
    return total_ns / count / 1000.0

rtnl_mutex_wait_us = avg_us(rtnl_wait_sum_ns, rtnl_wait_count)
fib_insert_alias_us = avg_us(sum_ns("fib_insert_alias"), row_count("fib_insert_alias"))
netlink_broadcast_us = avg_us(sum_ns("netlink_broadcast_filtered"), row_count("netlink_broadcast_filtered"))
selected_total_us = rtnl_mutex_wait_us + fib_insert_alias_us + netlink_broadcast_us
fib_rps_text = meta.get("fib_rps", "").strip() or meta.get("routes_per_s", "").strip() or "0"
total_target_count = meta.get("total_target_count", "").strip() or str(configured_count)
routes_sent = int(float(meta.get("routes_sent", "0") or 0.0))
coverage_ref = routes_sent if routes_sent > 0 else int(float(meta.get("routes_in_table", "0") or 0.0))
if coverage_ref > 0 and route_count < int(0.95 * coverage_ref):
    raise SystemExit(
        f"partial breakdown capture: traced route_count={route_count} coverage_ref={coverage_ref}"
    )

with open(out_csv_path, "a", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow(
        [
            threads,
            listeners,
            configured_count,
            count_mode,
            total_target_count,
            batch,
            target_comm,
            funcs,
            route_count,
            f"{float(fib_rps_text):.2f}",
            f"{rtnl_mutex_wait_us:.3f}",
            f"{fib_insert_alias_us:.3f}",
            f"{netlink_broadcast_us:.3f}",
            f"{selected_total_us:.3f}",
            out_dir,
        ]
    )
PY
}

for threads in "${THREADS_ARR[@]}"; do
  [[ "$threads" =~ ^[0-9]+$ ]] || { echo "Illegal thread point: $threads" >&2; exit 1; }
  out_dir="$ROOT/t${threads}"
  mkdir -p "$out_dir"
  ready_file="$out_dir/pre_inject.ready"
  wait_file="$out_dir/pre_inject.go"
  ns_suffix=$(printf '%03x' "$(( (BASHPID + LISTENERS * 17 + threads * 31) % 4096 ))")
  inject_ns="inj${ns_suffix}"
  listener_ns_prefix="l${ns_suffix}"
  host_if="h${ns_suffix}"
  peer_if="p${ns_suffix}"
  rm -f "$ready_file" "$wait_file"

  log "threads=$threads bench start"
  bench_threads="$threads"
  injector_processes=1
  if [[ "$INJECTOR_MODE" == "processes" ]]; then
    bench_threads="$THREADS_PER_PROCESS"
    injector_processes="$threads"
  fi
  env \
    LISTENERS="$LISTENERS" \
    COUNT="$COUNT" \
    THREADS="$bench_threads" \
    INJECTOR_PROCESSES="$injector_processes" \
    INJECTOR_THREADS_PER_PROCESS="$THREADS_PER_PROCESS" \
    INJECTOR_COUNT_MODE="$COUNT_MODE" \
    BATCH="$BATCH" \
    VERIFY_TIMEOUT_SEC="$VERIFY_TIMEOUT_SEC" \
    FIB_PROBE=0 \
    FIB_PROTO="$FIB_PROTO" \
    INJECT_NS="$inject_ns" \
    LISTENER_NS_PREFIX="$listener_ns_prefix" \
    HOST_IF="$host_if" \
    PEER_IF="$peer_if" \
    PRE_INJECT_READY_FILE="$ready_file" \
    PRE_INJECT_WAIT_FILE="$wait_file" \
    PRE_INJECT_TIMEOUT_SEC="$PRE_INJECT_TIMEOUT_SEC" \
    bash "$RUN_BENCH_SCRIPT" "$out_dir" \
    >"$out_dir/bench.stdout" 2>"$out_dir/bench.stderr" &
  bench_pid=$!

  if ! wait_for_ready_file "$ready_file" "$bench_pid"; then
    log "threads=$threads ready gate failed"
    wait "$bench_pid" || true
    record_failure "$threads" "$out_dir" "ready_gate_failed"
    continue
  fi

  log "threads=$threads breakdown start"
  ATTACH_TIMEOUT_SEC=60 \
    STOP_GRACE_SEC=10 \
    HARD_TIMEOUT_SEC="$BREAKDOWN_TIMEOUT_SEC" \
    ENABLE_HIST=0 \
    bash "$BREAKDOWN_SCRIPT" "$DURATION_SEC" "$out_dir/breakdown" "$TARGET_COMM" "$FUNCS" \
    >"$out_dir/breakdown.stdout" 2>"$out_dir/breakdown.stderr" &
  breakdown_pid=$!

  if ! wait_for_breakdown_start "$out_dir/breakdown" "$breakdown_pid"; then
    log "threads=$threads breakdown failed to start"
    wait "$bench_pid" || true
    kill -TERM "$breakdown_pid" 2>/dev/null || true
    record_failure "$threads" "$out_dir" "breakdown_start_failed"
    continue
  fi

  : >"$wait_file"
  log "threads=$threads injector released"

  if ! wait "$bench_pid"; then
    record_failure "$threads" "$out_dir" "bench_exit_nonzero"
    kill -TERM "$breakdown_pid" 2>/dev/null || true
    continue
  fi
  log "threads=$threads bench done"

  kill -TERM "$breakdown_pid" 2>/dev/null || true

  if ! wait_pid_with_timeout "$breakdown_pid" "$BREAKDOWN_TIMEOUT_SEC"; then
    kill -TERM "$breakdown_pid" 2>/dev/null || true
    sleep 2
    kill -KILL "$breakdown_pid" 2>/dev/null || true
    record_failure "$threads" "$out_dir" "breakdown_timeout"
    continue
  fi

  if ! wait "$breakdown_pid"; then
    record_failure "$threads" "$out_dir" "breakdown_exit_nonzero"
    continue
  fi
  log "threads=$threads breakdown done"

  if [[ ! -s "$out_dir/breakdown/summary.csv" ]] || [[ "$(wc -l < "$out_dir/breakdown/summary.csv")" -le 1 ]]; then
    record_failure "$threads" "$out_dir" "breakdown_summary_empty"
    continue
  fi

  if ! write_summary_row "$threads" "$out_dir"; then
    record_failure "$threads" "$out_dir" "summary_row_failed"
    continue
  fi

  printf 'status=ok\n' >"$out_dir/breakdown.status"
done

log "fig4 injector breakdown complete root=$ROOT"
