#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_constellation_blackhole_test.sh OUT_DIR LINKS

示例:
  sudo env \
    FLOWSET_MODE=fault_adjacent \
    REPEATS=5 \
    PING_INTERVAL_SEC=0.005 \
    PRE_FAULT_SEC=1 \
    MEASURE_SEC=12 \
    READY_TIMEOUT_SEC=180 \
    BASELINE_HOLD_SEC=5 \
    PHASE_POLL_SEC=0.05 \
    STATUS_LOG_SEC=5 \
    ENABLE_FIB_TIMELINE=1 \
    FIB_IDLE_MS=5000 \
    FIB_MAX_SEC=240 \
    bash scripts/measurements/run_constellation_blackhole_test.sh \
    /tmp/constellation_blackhole_interplane_1 \
    S36_11:S37_11

说明:
  - 面向当前 Sxx_yy 星座
  - 会执行严格基线检查、持续 ping、多链路同时故障注入、恢复对齐
  - 每轮输出黑洞结果与 phase audit
  - ENABLE_FIB_TIMELINE=0 可关闭 bpftrace 路由安装时间线，适合轻量主测量
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || $# -lt 2 ]]; then
  usage
  exit $([[ $# -lt 2 ]] && echo 2 || echo 0)
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONTROLLER="$SCRIPT_DIR/constellation_blackhole_controller.py"

OUT_DIR="$1"
LINKS="$2"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }
[[ -f "$CONTROLLER" ]] || { echo "缺少控制器: $CONTROLLER" >&2; exit 2; }

mkdir -p "$OUT_DIR"

exec python3 "$CONTROLLER" measure \
  --out-dir "$OUT_DIR" \
  --links "$LINKS"
