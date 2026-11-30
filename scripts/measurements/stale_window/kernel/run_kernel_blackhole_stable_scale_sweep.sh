#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_kernel_blackhole_stable_scale_sweep.sh [OUT_DIR]

说明:
  - 串行扫描不同 kernel mesh 规模下的 blackhole stable window
  - 每个规模自动:
    1) 清理并建拓扑
    2) 运行 repeated UDP stale-window measurement
    3) 从 repeat/flow_stability_summary.csv 提取指定 flow_id / flow_ids 的汇总
    4) 成功时清理该规模现场；失败时默认停止并保留现场
  - 根目录会持续产出:
    - progress.log
    - summary.csv
    - failed_scales.csv

环境变量:
  SIZES=500,1000,1500,2000
  REPEATS=10
  FLOWSET_MODE=fault_edge_only
  FLOW_ID=fault_edge_lr
  FLOW_IDS=fault_edge_lr,fault_edge_rl
  LINK_DELAY=5ms
  INSTANCE_NAME=kernel-scale-sweep
  PRECHECK_INITIAL_SETTLE_SEC=30
  PRECHECK_TIMEOUT_SEC=180
  PRECHECK_POLL_SEC=5
  CLEAN_BETWEEN_SCALES=1
  STOP_ON_FAILURE=1
  PRESERVE_FAILED_TOPOLOGY=1
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
RUNNER="$SCRIPT_DIR/run_kernel_measurement.sh"
CLEAN_SCRIPT="$SCRIPT_DIR/network/del_kernel_topology.sh"

OUT_DIR="${1:-/tmp/kernel_blackhole_stable_scale_sweep_$(date +%Y%m%d_%H%M%S)}"
SIZES="${SIZES:-500,1000,1500,2000,2500,3000}"
REPEATS="${REPEATS:-10}"
FLOWSET_MODE="${FLOWSET_MODE:-fault_edge_only}"
FLOW_ID="${FLOW_ID:-fault_edge_lr}"
FLOW_IDS="${FLOW_IDS:-$FLOW_ID}"
LINK_DELAY="${LINK_DELAY:-5ms}"
INSTANCE_NAME="${INSTANCE_NAME:-kernel-scale-sweep}"
CLEAN_BETWEEN_SCALES="${CLEAN_BETWEEN_SCALES:-1}"
STOP_ON_FAILURE="${STOP_ON_FAILURE:-1}"
PRESERVE_FAILED_TOPOLOGY="${PRESERVE_FAILED_TOPOLOGY:-1}"
PRECHECK_INITIAL_SETTLE_SEC="${PRECHECK_INITIAL_SETTLE_SEC:-30}"
PRECHECK_TIMEOUT_SEC="${PRECHECK_TIMEOUT_SEC:-180}"
PRECHECK_POLL_SEC="${PRECHECK_POLL_SEC:-5}"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }
[[ -f "$RUNNER" ]] || { echo "缺少脚本: $RUNNER" >&2; exit 2; }
[[ -f "$CLEAN_SCRIPT" ]] || { echo "缺少脚本: $CLEAN_SCRIPT" >&2; exit 2; }
[[ "$REPEATS" =~ ^[0-9]+$ ]] || { echo "非法 REPEATS=$REPEATS" >&2; exit 2; }

mkdir -p "$OUT_DIR"
PROGRESS_LOG="$OUT_DIR/progress.log"
SUMMARY_CSV="$OUT_DIR/summary.csv"
FAILED_CSV="$OUT_DIR/failed_scales.csv"
STATUS_FILE="$OUT_DIR/status.env"

touch "$PROGRESS_LOG"
echo "size,mesh_planes,mesh_sats,repeats,flow_id,sample_count,valid_recovery_count,avg_blackhole_first_ms,max_blackhole_first_ms,avg_blackhole_stable_ms,max_blackhole_stable_ms,avg_trigger_to_recovered_first_estimate_ms,max_trigger_to_recovered_first_estimate_ms,avg_trigger_to_recovered_stable_estimate_ms,max_trigger_to_recovered_stable_estimate_ms,avg_fixed_window_loss_rate_pct,max_fixed_window_loss_rate_pct,scale_dir" >"$SUMMARY_CSV"
echo "size,mesh_planes,mesh_sats,reason,scale_dir" >"$FAILED_CSV"

log() {
  local msg="$*"
  printf '[%s] %s\n' "$(date '+%F %T')" "$msg" | tee -a "$PROGRESS_LOG" >/dev/null
}

write_status() {
  local state="$1"
  local current_size="${2:-}"
  local failure_reason="${3:-}"
  local failed_scale_dir="${4:-}"
  cat >"$STATUS_FILE" <<EOF
state=$state
ts=$(date '+%F %T')
out_dir=$OUT_DIR
sizes=$SIZES
repeats=$REPEATS
flowset_mode=$FLOWSET_MODE
flow_id=$FLOW_ID
flow_ids=$FLOW_IDS
link_delay=$LINK_DELAY
instance_name=$INSTANCE_NAME
current_size=$current_size
stop_on_failure=$STOP_ON_FAILURE
preserve_failed_topology=$PRESERVE_FAILED_TOPOLOGY
failure_reason=$failure_reason
failed_scale_dir=$failed_scale_dir
EOF
}

cleanup_topology() {
  if [[ "$CLEAN_BETWEEN_SCALES" != "1" ]]; then
    return 0
  fi
  INSTANCE_NAME="$INSTANCE_NAME" bash "$CLEAN_SCRIPT" >>"$PROGRESS_LOG" 2>&1 || true
}

record_scale_failure() {
  local size="$1"
  local planes="$2"
  local sats="$3"
  local reason="$4"
  local scale_dir="$5"
  local detail="${6:-}"

  if [[ -n "$detail" ]]; then
    log "size=$size failed during $reason: $detail"
  else
    log "size=$size failed during $reason"
  fi
  echo "$size,$planes,$sats,$reason,$scale_dir" >>"$FAILED_CSV"

  if [[ "$STOP_ON_FAILURE" == "1" ]]; then
    write_status failed "$size" "$reason" "$scale_dir"
    if [[ "$PRESERVE_FAILED_TOPOLOGY" == "1" ]]; then
      log "size=$size stop on failure enabled; preserving topology for inspection at $scale_dir"
    else
      log "size=$size stop on failure enabled; cleaning topology before exit"
      cleanup_topology
    fi
    exit 1
  fi

  cleanup_topology
}

size_to_dims() {
  python3 - "$1" <<'PY'
import math
import sys

size = int(sys.argv[1])
best = None
for a in range(2, int(math.isqrt(size)) + 1):
    if size % a != 0:
        continue
    b = size // a
    score = abs(b - a)
    cand = (score, a, b)
    if best is None or cand < best:
        best = cand
if best is None:
    raise SystemExit(f"cannot derive non-trivial mesh dimensions from size={size}")
_, a, b = best
print(f"{a},{b}")
PY
}

extract_summary_rows() {
  local size="$1"
  local planes="$2"
  local sats="$3"
  local scale_dir="$4"
  local csv_path="$scale_dir/repeat/flow_stability_summary.csv"
  python3 - "$csv_path" "$FLOW_IDS" "$size" "$planes" "$sats" "$REPEATS" "$scale_dir" <<'PY'
import csv
import sys
from pathlib import Path

path = Path(sys.argv[1])
flow_ids = [item.strip() for item in sys.argv[2].split(",") if item.strip()]
prefix = sys.argv[3:]
if not path.exists():
    raise SystemExit(f"missing summary csv: {path}")

with path.open(newline="", encoding="utf-8") as fh:
    rows = list(csv.DictReader(fh))

found = set()
for flow_id in flow_ids:
    for row in rows:
        if row.get("flow_id") != flow_id:
            continue
        cols = [
            *prefix,
            flow_id,
            row.get("sample_count", ""),
            row.get("valid_recovery_count", ""),
            row.get("avg_blackhole_first_ms", ""),
            row.get("max_blackhole_first_ms", ""),
            row.get("avg_blackhole_stable_ms", ""),
            row.get("max_blackhole_stable_ms", ""),
            row.get("avg_trigger_to_recovered_first_estimate_ms", ""),
            row.get("max_trigger_to_recovered_first_estimate_ms", ""),
            row.get("avg_trigger_to_recovered_stable_estimate_ms", ""),
            row.get("max_trigger_to_recovered_stable_estimate_ms", ""),
            row.get("avg_fixed_window_loss_rate_pct", ""),
            row.get("max_fixed_window_loss_rate_pct", ""),
            prefix[-1],
        ]
        print(",".join(cols))
        found.add(flow_id)
        break

missing = [flow_id for flow_id in flow_ids if flow_id not in found]
if missing:
    raise SystemExit(f"missing flow_id(s)={','.join(missing)} in {path}")
PY
}

write_status running
cleanup_topology

IFS=',' read -r -a size_list <<<"$SIZES"

for raw_size in "${size_list[@]}"; do
  size="$(echo "$raw_size" | xargs)"
  [[ -n "$size" ]] || continue
  if ! [[ "$size" =~ ^[0-9]+$ ]]; then
    log "skip invalid size=$size"
    echo "$size,,,invalid_size," >>"$FAILED_CSV"
    continue
  fi

  write_status running "$size"

  if ! dims="$(size_to_dims "$size" 2>>"$PROGRESS_LOG")"; then
    log "size=$size failed: cannot derive mesh dimensions"
    echo "$size,,,bad_dimensions," >>"$FAILED_CSV"
    continue
  fi
  planes="${dims%,*}"
  sats="${dims#*,}"
  scale_dir="$OUT_DIR/s${size}"
  mkdir -p "$scale_dir"

  log "size=$size start planes=$planes sats=$sats repeats=$REPEATS link_delay=$LINK_DELAY"

  if ! INSTANCE_NAME="$INSTANCE_NAME" \
    FLOWSET_MODE="$FLOWSET_MODE" \
    SCALE=1 \
    MESH_PLANES="$planes" \
    MESH_SATS="$sats" \
    LINK_DELAY="$LINK_DELAY" \
    PRECHECK_INITIAL_SETTLE_SEC="$PRECHECK_INITIAL_SETTLE_SEC" \
    PRECHECK_TIMEOUT_SEC="$PRECHECK_TIMEOUT_SEC" \
    PRECHECK_POLL_SEC="$PRECHECK_POLL_SEC" \
    bash "$RUNNER" repeat "$scale_dir" "$REPEATS" >>"$PROGRESS_LOG" 2>&1; then
    record_scale_failure "$size" "$planes" "$sats" "measurement_failed" "$scale_dir"
    continue
  fi

  if ! rows="$(extract_summary_rows "$size" "$planes" "$sats" "$scale_dir" 2>>"$PROGRESS_LOG")"; then
    record_scale_failure "$size" "$planes" "$sats" "summary_extract_failed" "$scale_dir"
    continue
  fi

  printf '%s\n' "$rows" >>"$SUMMARY_CSV"
  log "size=$size done flow_ids=$FLOW_IDS avg_blackhole_stable_ms=$(echo "$rows" | awk -F',' 'NR==1 {print $11}')"

  cleanup_topology
done

write_status done
log "scale sweep done: summary=$SUMMARY_CSV failed=$FAILED_CSV"
