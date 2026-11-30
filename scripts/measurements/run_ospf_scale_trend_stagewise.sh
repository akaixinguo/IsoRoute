#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_ospf_scale_trend_stagewise.sh [OUT_DIR]

环境变量:
  SCALES=1,10,50,100,500   要测试的背景域规模
  REPEATS=5                每个规模的重复次数
  OBS_STATIC_ROUTES=1500   每个观测节点注入的 static /24 数量
  FLOWSET_MODE=fault_edge_only
  PING_INTERVAL_SEC=0.005
  PRE_FAULT_SEC=1
  MEASURE_SEC=30
  SETTLE_SEC=3
  READY_TIMEOUT_SEC=420
  PHASE_POLL_SEC=0.05
  STATUS_LOG_SEC=5
  BASELINE_HOLD_SEC=5
  RECOVERY_OBSERVE_TIMEOUT_SEC=420
  KEEP_LAST_TOPOLOGY=0     最后一个 scale 测完后是否保留现场

说明:
  1. 该脚本按 scale 串行执行，每个 scale 分为 build / precheck / measure 三个显式阶段。
  2. build 阶段内部会继续写 topology.stage，细分 cleanup / config / containers / links / frr / collect_observation_ns。
  3. 每个 scale 都会写:
     - scale_XXXX.status
     - build_sXXXX/build.log
     - build_sXXXX/scale_XXXX/topology.stage
     - measure_sXXXX/
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
BUILD_SCRIPT="$SCRIPT_DIR/run_ospf_independence_distortion.sh"
PRECHECK_SCRIPT="$SCRIPT_DIR/precheck_faultadj_flowset.sh"
MEASURE_SCRIPT="$SCRIPT_DIR/run_ospf_representative_flowset.sh"

OUT_DIR="${1:-/tmp/ospf_scale_trend_stagewise_$(date +%Y%m%d_%H%M%S)}"
SCALES="${SCALES:-1,10,50,100,500}"
REPEATS="${REPEATS:-5}"
OBS_STATIC_ROUTES="${OBS_STATIC_ROUTES:-1500}"
FLOWSET_MODE="${FLOWSET_MODE:-fault_edge_only}"
PING_INTERVAL_SEC="${PING_INTERVAL_SEC:-0.005}"
PRE_FAULT_SEC="${PRE_FAULT_SEC:-1}"
MEASURE_SEC="${MEASURE_SEC:-30}"
SETTLE_SEC="${SETTLE_SEC:-3}"
READY_TIMEOUT_SEC="${READY_TIMEOUT_SEC:-420}"
PHASE_POLL_SEC="${PHASE_POLL_SEC:-0.05}"
STATUS_LOG_SEC="${STATUS_LOG_SEC:-5}"
BASELINE_HOLD_SEC="${BASELINE_HOLD_SEC:-5}"
RECOVERY_OBSERVE_TIMEOUT_SEC="${RECOVERY_OBSERVE_TIMEOUT_SEC:-420}"
KEEP_LAST_TOPOLOGY="${KEEP_LAST_TOPOLOGY:-0}"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v docker >/dev/null 2>&1 || { echo "缺少 docker" >&2; exit 2; }
[[ -f "$BUILD_SCRIPT" ]] || { echo "缺少脚本: $BUILD_SCRIPT" >&2; exit 2; }
[[ -f "$PRECHECK_SCRIPT" ]] || { echo "缺少脚本: $PRECHECK_SCRIPT" >&2; exit 2; }
[[ -f "$MEASURE_SCRIPT" ]] || { echo "缺少脚本: $MEASURE_SCRIPT" >&2; exit 2; }

mkdir -p "$OUT_DIR"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

write_scale_status() {
  local scale4="$1" stage="$2" state="$3"
  cat >"$OUT_DIR/scale_${scale4}.status" <<EOF
stage=$stage
state=$state
ts=$(date '+%F %T')
EOF
}

cleanup_labelled_topology() {
  local -a cids=()
  mapfile -t cids < <(docker ps -aq --filter 'label=ospf.independence=oidexp' 2>/dev/null || true)
  if (( ${#cids[@]} > 0 )); then
    docker rm -f "${cids[@]}" >/dev/null 2>&1 || true
  fi
}

run_one_scale() {
  local scale="$1" scale4="$2"
  local build_root="$OUT_DIR/build_s${scale4}"
  local measure_root="$OUT_DIR/measure_s${scale4}"
  local topology_stage="$build_root/topology.stage"
  local build_log="$build_root/build.log"
  local meta_env="$build_root/scale_${scale4}/meta.env"
  local precheck_csv="$build_root/scale_${scale4}/faultedge_precheck.csv"
  mkdir -p "$build_root" "$measure_root"

  write_scale_status "$scale4" "build" "running"
  log "scale=$scale build start"
  env \
    BUILD_ONLY=1 \
    KEEP_TOPOLOGY=1 \
    SCALES="$scale" \
    OBS_STATIC_ROUTES="$OBS_STATIC_ROUTES" \
    TOPO_STAGE_STATUS_FILE="$topology_stage" \
    bash "$BUILD_SCRIPT" "$build_root" | tee "$build_log"

  [[ -f "$meta_env" ]] || { echo "build 完成但缺少 meta.env: $meta_env" >&2; return 4; }
  write_scale_status "$scale4" "build" "done"

  write_scale_status "$scale4" "precheck" "running"
  log "scale=$scale precheck start"
  env FLOWSET_MODE="$FLOWSET_MODE" bash "$PRECHECK_SCRIPT" "$meta_env" "$precheck_csv"
  write_scale_status "$scale4" "precheck" "done"

  write_scale_status "$scale4" "measure" "running"
  log "scale=$scale measure start"
  env \
    FLOWSET_MODE="$FLOWSET_MODE" \
    PING_INTERVAL_SEC="$PING_INTERVAL_SEC" \
    REPEATS="$REPEATS" \
    RECOVERY_RESTART_MODE=none \
    STRICT_RECOVERY=1 \
    BASELINE_HOLD_SEC="$BASELINE_HOLD_SEC" \
    PRE_FAULT_SEC="$PRE_FAULT_SEC" \
    MEASURE_SEC="$MEASURE_SEC" \
    SETTLE_SEC="$SETTLE_SEC" \
    READY_TIMEOUT_SEC="$READY_TIMEOUT_SEC" \
    PHASE_POLL_SEC="$PHASE_POLL_SEC" \
    STATUS_LOG_SEC="$STATUS_LOG_SEC" \
    RECOVERY_OBSERVE_TIMEOUT_SEC="$RECOVERY_OBSERVE_TIMEOUT_SEC" \
    bash "$MEASURE_SCRIPT" "$measure_root" "$meta_env"
  write_scale_status "$scale4" "measure" "done"

  if [[ "$KEEP_LAST_TOPOLOGY" != "1" ]]; then
    write_scale_status "$scale4" "cleanup" "running"
    cleanup_labelled_topology
    write_scale_status "$scale4" "cleanup" "done"
  fi
}

main() {
  local scale
  local -a scale_list=()
  IFS=',' read -r -a scale_list <<<"$SCALES"
  for scale in "${scale_list[@]}"; do
    scale="${scale// /}"
    [[ -n "$scale" ]] || continue
    [[ "$scale" =~ ^[0-9]+$ ]] || { echo "非法 scale: $scale" >&2; exit 3; }
    run_one_scale "$scale" "$(printf '%04d' "$scale")"
  done
}

main "$@"
