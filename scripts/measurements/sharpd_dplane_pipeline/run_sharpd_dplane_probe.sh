#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_sharpd_dplane_probe.sh [OUT_DIR]

默认行为:
  1. 清理当前 OSPF/SHARPD 实验容器与网络
  2. 搭建一个 1x1 的 sharpd 场景
  3. 对 `S1_1` 注入一批 /32 路由
  4. 采样 zebra dplane detailed/providers
  5. 移除路由并继续采样直到队列回落或超时

环境变量:
  OUT_DIR=/tmp/sharpd_dplane_probe_$(date +%Y%m%d_%H%M%S)
  OSPF_PREFIX=oidexp
  SHARP_PLANES=1
  SHARP_SATS=1
  SHARP_DELAY=0
  SHARP_ROUTE_COUNT=50000
  SHARP_TARGET_REGEX=^S1_1$
  SAMPLE_INTERVAL_SEC=0.5
  POST_INSTALL_HOLD_SEC=5
  POST_REMOVE_TIMEOUT_SEC=300
  QUIET_STREAK=5

说明:
  - 这个脚本会销毁当前实验环境，请只在确认后运行。
  - 之所以默认 1x1，是为了隔离 sharpd/zebra 路径本身，不把 OSPF 拓扑恢复因素混进来。
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../../.." && pwd -P)"

BUILD_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/build_constellation_parallel_netonly.sh"
DEL_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/delNet.sh"
PROBE_SCRIPT="$SCRIPT_DIR/sharpd_dplane_probe.py"

OUT_DIR="${1:-${OUT_DIR:-/tmp/sharpd_dplane_probe_$(date +%Y%m%d_%H%M%S)}}"
OSPF_PREFIX="${OSPF_PREFIX:-oidexp}"
SHARP_PLANES="${SHARP_PLANES:-1}"
SHARP_SATS="${SHARP_SATS:-1}"
SHARP_DELAY="${SHARP_DELAY:-0}"
SHARP_ROUTE_COUNT="${SHARP_ROUTE_COUNT:-50000}"
SHARP_TARGET_REGEX="${SHARP_TARGET_REGEX:-^S1_1$}"
SAMPLE_INTERVAL_SEC="${SAMPLE_INTERVAL_SEC:-0.5}"
POST_INSTALL_HOLD_SEC="${POST_INSTALL_HOLD_SEC:-5}"
POST_REMOVE_TIMEOUT_SEC="${POST_REMOVE_TIMEOUT_SEC:-300}"
QUIET_STREAK="${QUIET_STREAK:-5}"

mkdir -p "$OUT_DIR"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

cleanup_ospf() {
  local -a cids=()
  mapfile -t cids < <(docker ps -aq --filter "label=ospf.independence=${OSPF_PREFIX}" 2>/dev/null || true)
  if (( ${#cids[@]} > 0 )); then
    log "cleanup OSPF containers: ${#cids[@]}"
    docker rm -f "${cids[@]}" >/dev/null 2>&1 || true
  else
    log "no OSPF containers to cleanup"
  fi
}

log "cleanup current experiment environment"
cleanup_ospf
bash "$DEL_SCRIPT"

log "build sharpd testbed: ${SHARP_PLANES}x${SHARP_SATS}"
bash "$BUILD_SCRIPT" "$SHARP_PLANES" "$SHARP_SATS" "$SHARP_DELAY"

log "run sharpd dplane probe"
exec python3 "$PROBE_SCRIPT" \
  --out-dir "$OUT_DIR" \
  --target-regex "$SHARP_TARGET_REGEX" \
  --route-count "$SHARP_ROUTE_COUNT" \
  --sample-interval-sec "$SAMPLE_INTERVAL_SEC" \
  --post-install-hold-sec "$POST_INSTALL_HOLD_SEC" \
  --post-remove-timeout-sec "$POST_REMOVE_TIMEOUT_SEC" \
  --quiet-streak "$QUIET_STREAK"
