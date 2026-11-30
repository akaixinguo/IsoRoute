#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
NETWORK_DIR="$PROJECT_DIR/scripts/Network"
BUILD_SCRIPT="$NETWORK_DIR/build_constellation_parallel.sh"
CLEAN_SCRIPT="$NETWORK_DIR/delNet.sh"
TOPOLOGY_PY="$SCRIPT_DIR/mesh_topology.py"

OUT_DIR="${1:-}"

INSTANCE_NAME="${INSTANCE_NAME:-mesh}"
CONTAINER_PREFIX="${CONTAINER_PREFIX:-${INSTANCE_NAME}-}"
MESH_PLANES="${MESH_PLANES:-5}"
MESH_SATS="${MESH_SATS:-5}"
LINK_DELAY="${LINK_DELAY:-0ms}"
DOCKER_IMAGE="${DOCKER_IMAGE:-quay.io/frrouting/frr:9.1.3}"
CLEAN_FIRST="${CLEAN_FIRST:-1}"
ENABLE_DUMMY_DEFAULT="${ENABLE_DUMMY_DEFAULT:-1}"

usage() {
  cat <<EOF
usage:
  sudo $0 OUT_DIR

Build a shared mesh(Grid+) topology through scripts/Network and write a mesh meta.env.

Environment knobs:
  INSTANCE_NAME=$INSTANCE_NAME
  CONTAINER_PREFIX=$CONTAINER_PREFIX
  MESH_PLANES=$MESH_PLANES
  MESH_SATS=$MESH_SATS
  LINK_DELAY=$LINK_DELAY
  DOCKER_IMAGE=$DOCKER_IMAGE
  CLEAN_FIRST=$CLEAN_FIRST
  ENABLE_DUMMY_DEFAULT=$ENABLE_DUMMY_DEFAULT
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || -z "$OUT_DIR" ]]; then
  usage
  exit $([[ -z "$OUT_DIR" ]] && echo 2 || echo 0)
fi

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }
[[ -f "$BUILD_SCRIPT" ]] || { echo "缺少构建脚本: $BUILD_SCRIPT" >&2; exit 2; }
[[ -f "$CLEAN_SCRIPT" ]] || { echo "缺少清理脚本: $CLEAN_SCRIPT" >&2; exit 2; }
[[ -f "$TOPOLOGY_PY" ]] || { echo "缺少拓扑脚本: $TOPOLOGY_PY" >&2; exit 2; }

mkdir -p "$OUT_DIR"
META_ENV_PATH="$OUT_DIR/meta.env"

if [[ "$CLEAN_FIRST" == "1" ]]; then
  INSTANCE_NAME="$INSTANCE_NAME" bash "$CLEAN_SCRIPT"
fi

INSTANCE_NAME="$INSTANCE_NAME" \
CONTAINER_NAME_PREFIX="$CONTAINER_PREFIX" \
DOCKER_IMAGE="$DOCKER_IMAGE" \
ENABLE_DUMMY_DEFAULT="$ENABLE_DUMMY_DEFAULT" \
bash "$BUILD_SCRIPT" "$MESH_PLANES" "$MESH_SATS" "$LINK_DELAY"

python3 "$TOPOLOGY_PY" export-env \
  --mesh-planes "$MESH_PLANES" \
  --mesh-sats "$MESH_SATS" \
  --container-prefix "$CONTAINER_PREFIX" \
  --instance-name "$INSTANCE_NAME" \
  >"$META_ENV_PATH"

echo "meta_env=$META_ENV_PATH"
