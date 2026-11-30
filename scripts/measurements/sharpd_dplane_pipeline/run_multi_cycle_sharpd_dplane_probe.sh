#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_multi_cycle_sharpd_dplane_probe.sh [OUT_DIR]

默认行为:
  1. 复用当前 sharpd 容器环境
  2. 对匹配目标做多轮 install/remove
  3. 全程采样 zebra dplane detailed/providers
  4. 输出逐轮汇总与全程/按轮图

环境变量:
  OUT_DIR=/tmp/sharpd_dplane_multicycle_$(date +%Y%m%d_%H%M%S)
  SHARP_TARGET_REGEX=^S1_1$
  SHARP_CYCLES=5
  SHARP_ROUTE_COUNT=50000
  SAMPLE_INTERVAL_SEC=0.5
  POST_INSTALL_HOLD_SEC=5
  POST_REMOVE_TIMEOUT_SEC=300
  INTER_CYCLE_SLEEP_SEC=0
  PRE_CYCLE_QUIET_TIMEOUT_SEC=10
  QUIET_STREAK=5
  INJECT_JOBS=1
  INJECT_TIMEOUT_SEC=300

说明:
  - 该脚本不会建场/删场，只在当前 sharpd 环境上执行多轮测量。
  - 如果要固定目标集合，请确保 target-regex 只匹配你想采样的容器。
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROBE_SCRIPT="$SCRIPT_DIR/multi_cycle_sharpd_dplane_probe.py"

OUT_DIR="${1:-${OUT_DIR:-/tmp/sharpd_dplane_multicycle_$(date +%Y%m%d_%H%M%S)}}"
SHARP_TARGET_REGEX="${SHARP_TARGET_REGEX:-^S1_1$}"
SHARP_CYCLES="${SHARP_CYCLES:-5}"
SHARP_ROUTE_COUNT="${SHARP_ROUTE_COUNT:-50000}"
SAMPLE_INTERVAL_SEC="${SAMPLE_INTERVAL_SEC:-0.5}"
POST_INSTALL_HOLD_SEC="${POST_INSTALL_HOLD_SEC:-5}"
POST_REMOVE_TIMEOUT_SEC="${POST_REMOVE_TIMEOUT_SEC:-300}"
INTER_CYCLE_SLEEP_SEC="${INTER_CYCLE_SLEEP_SEC:-0}"
PRE_CYCLE_QUIET_TIMEOUT_SEC="${PRE_CYCLE_QUIET_TIMEOUT_SEC:-10}"
QUIET_STREAK="${QUIET_STREAK:-5}"
INJECT_JOBS="${INJECT_JOBS:-1}"
INJECT_TIMEOUT_SEC="${INJECT_TIMEOUT_SEC:-300}"

exec python3 "$PROBE_SCRIPT" \
  --out-dir "$OUT_DIR" \
  --target-regex "$SHARP_TARGET_REGEX" \
  --cycles "$SHARP_CYCLES" \
  --route-count "$SHARP_ROUTE_COUNT" \
  --sample-interval-sec "$SAMPLE_INTERVAL_SEC" \
  --post-install-hold-sec "$POST_INSTALL_HOLD_SEC" \
  --post-remove-timeout-sec "$POST_REMOVE_TIMEOUT_SEC" \
  --inter-cycle-sleep-sec "$INTER_CYCLE_SLEEP_SEC" \
  --pre-cycle-quiet-timeout-sec "$PRE_CYCLE_QUIET_TIMEOUT_SEC" \
  --quiet-streak "$QUIET_STREAK" \
  --inject-jobs "$INJECT_JOBS" \
  --inject-timeout-sec "$INJECT_TIMEOUT_SEC"
