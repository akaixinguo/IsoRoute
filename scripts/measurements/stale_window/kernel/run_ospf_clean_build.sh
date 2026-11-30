#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_ospf_clean_build.sh [OUT_DIR]

环境变量:
  SCALE=1                     单次只搭建一个背景域规模
  CLEAN_SCOPE=label           清理范围: none|label|all
  PREFIX=oidexp               实验容器前缀/label 值
  OBS_STATIC_ROUTES=0         每个观测节点注入的 static /24 数量，kernel stale-window 默认关闭
  BUILD_ONLY=1                固定为 1，仅搭建不测量
  KEEP_TOPOLOGY=1             固定为 1，保留现场供后续测试脚本复用

说明:
  1. 这个脚本只负责“清理 + 搭建”。
  2. 搭建完成后，结果目录内会产出:
     - build.status
     - build.exit
     - build.log
     - topology.stage
     - scale_XXXX/meta.env
  3. 后续故障注入/恢复/重复测试请使用独立脚本:
     `run_ospf_fault_recovery_test.sh`
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
BUILD_SCRIPT="$SCRIPT_DIR/../../run_ospf_independence_distortion.sh"
KERNEL_MESH_BUILD_SCRIPT="$SCRIPT_DIR/build_mesh_topology.sh"

OUT_DIR="${1:-/tmp/ospf_clean_build_scale_${SCALE:-1}_$(date +%Y%m%d_%H%M%S)}"
SCALE="${SCALE:-1}"
CLEAN_SCOPE="${CLEAN_SCOPE:-label}"
PREFIX="${PREFIX:-oidexp}"
OBS_STATIC_ROUTES="${OBS_STATIC_ROUTES:-0}"
TOPOLOGY_MODE="${TOPOLOGY_MODE:-mesh}"
INSTANCE_NAME="${INSTANCE_NAME:-kernel-mesh}"
CONTAINER_PREFIX="${CONTAINER_PREFIX:-${INSTANCE_NAME}-}"
MESH_PLANES="${MESH_PLANES:-5}"
MESH_SATS="${MESH_SATS:-5}"
LINK_DELAY="${LINK_DELAY:-0ms}"
DOCKER_IMAGE="${DOCKER_IMAGE:-quay.io/frrouting/frr:9.1.3}"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v docker >/dev/null 2>&1 || { echo "缺少 docker" >&2; exit 2; }
[[ -f "$BUILD_SCRIPT" ]] || { echo "缺少脚本: $BUILD_SCRIPT" >&2; exit 2; }
[[ -f "$KERNEL_MESH_BUILD_SCRIPT" ]] || { echo "缺少脚本: $KERNEL_MESH_BUILD_SCRIPT" >&2; exit 2; }
[[ "$SCALE" =~ ^[0-9]+$ ]] || { echo "非法 SCALE=$SCALE" >&2; exit 3; }

mkdir -p "$OUT_DIR"
trap 'finalize_build "$BUILD_RC"' EXIT

STATUS_FILE="$OUT_DIR/build.status"
EXIT_FILE="$OUT_DIR/build.exit"
LOG_FILE="$OUT_DIR/build.log"
TOPO_STAGE_FILE="$OUT_DIR/topology.stage"
SCALE4="$(printf '%04d' "$SCALE")"
META_ENV_PATH="$OUT_DIR/scale_${SCALE4}/meta.env"
BUILD_RC=1

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

write_status() {
  local state="$1"
  cat >"$STATUS_FILE" <<EOF
state=$state
ts=$(date '+%F %T')
scale=$SCALE
out_dir=$OUT_DIR
meta_env=$META_ENV_PATH
EOF
}

finalize_build() {
  local rc=${1:-1}
  echo "$rc" >"$EXIT_FILE"
  if (( rc == 0 )); then
    write_status done
    log "build done: meta_env=$META_ENV_PATH"
  else
    write_status failed
    log "build failed: rc=$rc log=$LOG_FILE"
  fi
}

cleanup_scope() {
  local -a cids=()
  case "$CLEAN_SCOPE" in
    none)
      log "skip cleanup (CLEAN_SCOPE=none)"
      ;;
    label)
      mapfile -t cids < <(docker ps -aq --filter "label=ospf.independence=${PREFIX}" 2>/dev/null || true)
      if (( ${#cids[@]} > 0 )); then
        log "cleanup label-scoped containers: ${#cids[@]}"
        docker rm -f "${cids[@]}" >/dev/null 2>&1 || true
      else
        log "no label-scoped containers to cleanup"
      fi
      ;;
    all)
      mapfile -t cids < <(docker ps -aq 2>/dev/null || true)
      if (( ${#cids[@]} > 0 )); then
        log "cleanup all containers: ${#cids[@]}"
        docker rm -f "${cids[@]}" >/dev/null 2>&1 || true
      else
        log "no containers to cleanup"
      fi
      ;;
    *)
      echo "未知 CLEAN_SCOPE=$CLEAN_SCOPE，支持 none|label|all" >&2
      exit 3
      ;;
  esac
}

write_status running
cleanup_scope

{
  log "build start: topology_mode=$TOPOLOGY_MODE scale=$SCALE out_dir=$OUT_DIR"
  if [[ "$TOPOLOGY_MODE" == "mesh" ]]; then
    SCALE_DIR="$OUT_DIR/scale_${SCALE4}"
    mkdir -p "$SCALE_DIR"
    INSTANCE_NAME="$INSTANCE_NAME" \
    CONTAINER_PREFIX="$CONTAINER_PREFIX" \
    MESH_PLANES="$MESH_PLANES" \
    MESH_SATS="$MESH_SATS" \
    LINK_DELAY="$LINK_DELAY" \
    DOCKER_IMAGE="$DOCKER_IMAGE" \
    CLEAN_FIRST=1 \
    bash "$KERNEL_MESH_BUILD_SCRIPT" "$SCALE_DIR"
  else
    BUILD_ONLY=1 \
    KEEP_TOPOLOGY=1 \
    SCALES="$SCALE" \
    PREFIX="$PREFIX" \
    OBS_STATIC_ROUTES="$OBS_STATIC_ROUTES" \
    TOPO_STAGE_STATUS_FILE="$TOPO_STAGE_FILE" \
    bash "$BUILD_SCRIPT" "$OUT_DIR"
  fi
} 2>&1 | tee "$LOG_FILE"

BUILD_RC=0
