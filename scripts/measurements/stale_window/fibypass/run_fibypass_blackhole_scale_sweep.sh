#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_fibypass_blackhole_scale_sweep.sh [OUT_DIR]

说明:
  - 串行扫描不同 FIBypass mesh 规模下的 blackhole 数据
  - 每个规模自动:
    1) 清理并建拓扑
    2) 用 socket1/16c agent 配置准备运行环境
    3) 分别运行 forward / reverse repeat
    4) 从 repeat_summary.csv 聚合写入根 summary.csv
    5) 成功时清场；失败时默认停止并保留现场

环境变量:
  SIZES=200,400,600,700,1200,1400,1600
  REPEATS=50
  LINK_DELAY=5ms
  INSTANCE_NAME=fibypass-mesh
  KCORRIDOR_CONTAINER_PREFIX=fibypass-mesh-
  AGENT_BIN=.../fpm_agent_socket1_16c_wrapper.sh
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
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/../../../.." && pwd -P)"
PREPARE_SCRIPT="$SCRIPT_DIR/prepare_kcorridor_env.sh"
RUNNER="$SCRIPT_DIR/run_kcorridor_measurement.sh"
CLEAN_SCRIPT="$PROJECT_DIR/scripts/Network/delNet.sh"

OUT_DIR="${1:-/tmp/fibypass_blackhole_scale_sweep_$(date +%Y%m%d_%H%M%S)_socket1_16c_r50}"
SIZES="${SIZES:-200,400,600,700,1200,1400,1600}"
REPEATS="${REPEATS:-50}"
LINK_DELAY="${LINK_DELAY:-5ms}"
INSTANCE_NAME="${INSTANCE_NAME:-fibypass-mesh}"
KCORRIDOR_CONTAINER_PREFIX="${KCORRIDOR_CONTAINER_PREFIX:-${INSTANCE_NAME}-}"
AGENT_BIN="${AGENT_BIN:-$SCRIPT_DIR/fpm_agent_socket1_16c_wrapper.sh}"
AGENT_LOG="${AGENT_LOG:-/dev/null}"
CLEAN_BETWEEN_SCALES="${CLEAN_BETWEEN_SCALES:-1}"
STOP_ON_FAILURE="${STOP_ON_FAILURE:-1}"
PRESERVE_FAILED_TOPOLOGY="${PRESERVE_FAILED_TOPOLOGY:-1}"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
[[ -x "$PREPARE_SCRIPT" ]] || { echo "缺少脚本: $PREPARE_SCRIPT" >&2; exit 2; }
[[ -x "$RUNNER" ]] || { echo "缺少脚本: $RUNNER" >&2; exit 2; }
[[ -x "$CLEAN_SCRIPT" ]] || { echo "缺少脚本: $CLEAN_SCRIPT" >&2; exit 2; }
[[ -x "$AGENT_BIN" ]] || { echo "缺少 agent wrapper: $AGENT_BIN" >&2; exit 2; }
[[ "$REPEATS" =~ ^[0-9]+$ ]] || { echo "非法 REPEATS=$REPEATS" >&2; exit 2; }

mkdir -p "$OUT_DIR"
PROGRESS_LOG="$OUT_DIR/progress.log"
SUMMARY_CSV="$OUT_DIR/summary.csv"
FAILED_CSV="$OUT_DIR/failed_scales.csv"
STATUS_FILE="$OUT_DIR/status.env"

touch "$PROGRESS_LOG"
echo "size,mesh_planes,mesh_sats,direction,repeats,sample_count,ok_count,metric_source,avg_blackhole_first_ms,max_blackhole_first_ms,avg_blackhole_stable_ms,max_blackhole_stable_ms,avg_trigger_to_recovered_first_estimate_ms,max_trigger_to_recovered_first_estimate_ms,avg_trigger_to_recovered_stable_estimate_ms,max_trigger_to_recovered_stable_estimate_ms,avg_fixed_window_loss_rate_pct,max_fixed_window_loss_rate_pct,repeat_csv" >"$SUMMARY_CSV"
echo "size,mesh_planes,mesh_sats,direction,reason,scale_dir" >"$FAILED_CSV"

log() {
  local msg="$*"
  printf '[%s] %s\n' "$(date '+%F %T')" "$msg" | tee -a "$PROGRESS_LOG" >/dev/null
}

write_status() {
  local state="$1"
  local current_size="${2:-}"
  local current_direction="${3:-}"
  local failure_reason="${4:-}"
  local failed_scale_dir="${5:-}"
  cat >"$STATUS_FILE" <<EOF
state=$state
ts=$(date '+%F %T')
out_dir=$OUT_DIR
sizes=$SIZES
repeats=$REPEATS
link_delay=$LINK_DELAY
instance_name=$INSTANCE_NAME
current_size=$current_size
current_direction=$current_direction
stop_on_failure=$STOP_ON_FAILURE
preserve_failed_topology=$PRESERVE_FAILED_TOPOLOGY
failure_reason=$failure_reason
failed_scale_dir=$failed_scale_dir
agent_bin=$AGENT_BIN
agent_log=$AGENT_LOG
EOF
}

cleanup_topology() {
  if [[ "$CLEAN_BETWEEN_SCALES" != "1" ]]; then
    return 0
  fi
  INSTANCE_NAME="$INSTANCE_NAME" bash "$CLEAN_SCRIPT" >>"$PROGRESS_LOG" 2>&1 || true
}

record_failure() {
  local size="$1"
  local planes="$2"
  local sats="$3"
  local direction="$4"
  local reason="$5"
  local scale_dir="$6"
  echo "$size,$planes,$sats,$direction,$reason,$scale_dir" >>"$FAILED_CSV"
  log "size=$size direction=$direction failed during $reason"

  if [[ "$STOP_ON_FAILURE" == "1" ]]; then
    write_status failed "$size" "$direction" "$reason" "$scale_dir"
    if [[ "$PRESERVE_FAILED_TOPOLOGY" == "1" ]]; then
      log "size=$size direction=$direction stop on failure enabled; preserving topology at $scale_dir"
    else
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
    cand = (abs(b - a), a, b)
    if best is None or cand < best:
        best = cand
if best is None:
    raise SystemExit(f"cannot derive non-trivial mesh dimensions from size={size}")
_, a, b = best
print(f"{a},{b}")
PY
}

reverse_env_file() {
  local meta_env="$1"
  local out_path="$2"
  python3 - "$meta_env" >"$out_path" <<'PY'
import sys
from pathlib import Path

meta = {}
for raw in Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    raw = raw.strip()
    if not raw or raw.startswith("#") or "=" not in raw:
        continue
    key, value = raw.split("=", 1)
    meta[key] = value

prefix = meta["container_prefix"]
next_plane = int(meta["next_plane"])
prev_sat = int(meta["prev_sat"])
center_sat = int(meta["center_sat"])
target_node = meta["target_node"]
target_ip = meta["target_ip"]
source_ip = meta["source_ip"]

new_if = f"v{target_node}_S{next_plane}_{prev_sat}"

print(f"SRC_CONTAINER={meta['target_container']}")
print(f"DST_CONTAINER={meta['source_container']}")
print(f"SRC_IP={target_ip}")
print(f"DST_IP={source_ip}")
print(f"OLD_IF={meta['fault_dev_b']}")
print(f"NEW_IF={new_if}")
print(f"CANARY_PREFIX={source_ip}/32")
print(f"RIB_CHECK_IF={meta['fault_dev_b']}")
PY
}

append_summary_rows() {
  local size="$1"
  local planes="$2"
  local sats="$3"
  local direction="$4"
  local repeat_csv="$5"
  python3 - "$size" "$planes" "$sats" "$direction" "$REPEATS" "$repeat_csv" >>"$SUMMARY_CSV" <<'PY'
import csv
import sys
from collections import Counter
from pathlib import Path

size, planes, sats, direction, repeats, csv_path = sys.argv[1:]
path = Path(csv_path)
if not path.exists():
    raise SystemExit(f"missing repeat summary: {path}")

rows = list(csv.DictReader(path.open(newline="", encoding="utf-8")))
if not rows:
    raise SystemExit(f"empty repeat summary: {path}")

ok_rows = [row for row in rows if row.get("status") == "ok"]

def nums(key: str):
    values = []
    for row in ok_rows:
        raw = (row.get(key) or "").strip()
        if not raw:
            continue
        try:
            values.append(float(raw))
        except ValueError:
            pass
    return values

def avg(values):
    return "" if not values else f"{sum(values) / len(values):.6f}"

def maxv(values):
    return "" if not values else f"{max(values):.6f}"

metric_source = ""
if ok_rows:
    metric_source = Counter((row.get("metric_source") or "") for row in ok_rows).most_common(1)[0][0]

row = [
    size,
    planes,
    sats,
    direction,
    repeats,
    str(len(rows)),
    str(len(ok_rows)),
    metric_source,
    avg(nums("blackhole_first_ms")),
    maxv(nums("blackhole_first_ms")),
    avg(nums("blackhole_stable_ms")),
    maxv(nums("blackhole_stable_ms")),
    avg(nums("trigger_to_recovered_first_estimate_ms")),
    maxv(nums("trigger_to_recovered_first_estimate_ms")),
    avg(nums("trigger_to_recovered_stable_estimate_ms")),
    maxv(nums("trigger_to_recovered_stable_estimate_ms")),
    avg(nums("fixed_window_loss_rate_pct")),
    maxv(nums("fixed_window_loss_rate_pct")),
    csv_path,
]
print(",".join(row))
PY
}

run_direction() {
  local size="$1"
  local planes="$2"
  local sats="$3"
  local direction="$4"
  local scale_dir="$5"
  local meta_env="$6"
  local env_file="${7:-}"
  local out_dir="$scale_dir/$direction"

  write_status running "$size" "$direction"
  log "size=$size direction=$direction repeat start repeats=$REPEATS"

  if [[ -n "$env_file" ]]; then
    # shellcheck disable=SC1090
    source "$env_file"
  fi

  PREPARE_FIRST=0 \
  INSTANCE_NAME="$INSTANCE_NAME" \
  KCORRIDOR_CONTAINER_PREFIX="$KCORRIDOR_CONTAINER_PREFIX" \
  META_ENV_PATH="$meta_env" \
  SRC_CONTAINER="${SRC_CONTAINER:-}" \
  DST_CONTAINER="${DST_CONTAINER:-}" \
  SRC_IP="${SRC_IP:-}" \
  DST_IP="${DST_IP:-}" \
  OLD_IF="${OLD_IF:-}" \
  NEW_IF="${NEW_IF:-}" \
  CANARY_PREFIX="${CANARY_PREFIX:-}" \
  RIB_CHECK_IF="${RIB_CHECK_IF:-}" \
  bash "$RUNNER" repeat "$out_dir" "$REPEATS" >>"$PROGRESS_LOG" 2>&1 || {
    record_failure "$size" "$planes" "$sats" "$direction" "measurement_failed" "$scale_dir"
  }

  append_summary_rows "$size" "$planes" "$sats" "$direction" "$out_dir/repeat_summary.csv"
  log "size=$size direction=$direction repeat done"
}

write_status running
cleanup_topology

IFS=',' read -r -a size_list <<<"$SIZES"
for size in "${size_list[@]}"; do
  [[ -n "$size" ]] || continue
  IFS=',' read -r planes sats <<<"$(size_to_dims "$size")"
  scale_dir="$OUT_DIR/s$size"
  build_dir="$scale_dir/build"
  meta_env="$build_dir/meta.env"
  reverse_env="$scale_dir/reverse.env"

  mkdir -p "$scale_dir"
  log "size=$size start planes=$planes sats=$sats repeats=$REPEATS link_delay=$LINK_DELAY"

  write_status running "$size" "prepare"
  BUILD_OUT_DIR="$build_dir" \
  BUILD_TOPOLOGY_FIRST=1 \
  INSTANCE_NAME="$INSTANCE_NAME" \
  KCORRIDOR_CONTAINER_PREFIX="$KCORRIDOR_CONTAINER_PREFIX" \
  MESH_PLANES="$planes" \
  MESH_SATS="$sats" \
  LINK_DELAY="$LINK_DELAY" \
  META_ENV_PATH="$meta_env" \
  AGENT_BIN="$AGENT_BIN" \
  AGENT_LOG="$AGENT_LOG" \
  bash "$PREPARE_SCRIPT" >>"$PROGRESS_LOG" 2>&1 || {
    record_failure "$size" "$planes" "$sats" "prepare" "prepare_failed" "$scale_dir"
  }

  reverse_env_file "$meta_env" "$reverse_env"

  unset SRC_CONTAINER DST_CONTAINER SRC_IP DST_IP OLD_IF NEW_IF CANARY_PREFIX RIB_CHECK_IF
  run_direction "$size" "$planes" "$sats" "forward" "$scale_dir" "$meta_env"

  unset SRC_CONTAINER DST_CONTAINER SRC_IP DST_IP OLD_IF NEW_IF CANARY_PREFIX RIB_CHECK_IF
  run_direction "$size" "$planes" "$sats" "reverse" "$scale_dir" "$meta_env" "$reverse_env"

  cleanup_topology
done

write_status done
log "fibypass blackhole scale sweep done"
