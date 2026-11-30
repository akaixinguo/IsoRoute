#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
NETWORK_DIR="$SCRIPT_DIR/network"
BUILD_SCRIPT="$NETWORK_DIR/build_constellation_kernel.sh"
CLEAN_SCRIPT="$NETWORK_DIR/del_kernel_topology.sh"
TOPOLOGY_PY="$SCRIPT_DIR/../share/mesh_topology.py"

OUT_DIR="${1:-}"

INSTANCE_NAME="${INSTANCE_NAME:-kernel-mesh}"
CONTAINER_PREFIX="${CONTAINER_PREFIX:-${INSTANCE_NAME}-}"
MESH_PLANES="${MESH_PLANES:-5}"
MESH_SATS="${MESH_SATS:-5}"
LINK_DELAY="${LINK_DELAY:-0ms}"
DOCKER_IMAGE="${DOCKER_IMAGE:-quay.io/frrouting/frr:9.1.3}"
CLEAN_FIRST="${CLEAN_FIRST:-1}"

usage() {
  cat <<EOF
usage:
  sudo $0 OUT_DIR

Build a kernel-only mesh topology through stale_window/kernel/network and write a mesh meta.env.

Environment knobs:
  INSTANCE_NAME=$INSTANCE_NAME
  CONTAINER_PREFIX=$CONTAINER_PREFIX
  MESH_PLANES=$MESH_PLANES
  MESH_SATS=$MESH_SATS
  LINK_DELAY=$LINK_DELAY
  DOCKER_IMAGE=$DOCKER_IMAGE
  CLEAN_FIRST=$CLEAN_FIRST
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || -z "$OUT_DIR" ]]; then
  usage
  exit $([[ -z "$OUT_DIR" ]] && echo 2 || echo 0)
fi

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "please run as root" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "missing python3" >&2; exit 2; }
[[ -f "$BUILD_SCRIPT" ]] || { echo "missing build script: $BUILD_SCRIPT" >&2; exit 2; }
[[ -f "$CLEAN_SCRIPT" ]] || { echo "missing cleanup script: $CLEAN_SCRIPT" >&2; exit 2; }
[[ -f "$TOPOLOGY_PY" ]] || { echo "missing topology helper: $TOPOLOGY_PY" >&2; exit 2; }

mkdir -p "$OUT_DIR"
META_ENV_PATH="$OUT_DIR/meta.env"

if [[ "$CLEAN_FIRST" == "1" ]]; then
  INSTANCE_NAME="$INSTANCE_NAME" bash "$CLEAN_SCRIPT"
fi

INSTANCE_NAME="$INSTANCE_NAME" \
CONTAINER_NAME_PREFIX="$CONTAINER_PREFIX" \
DOCKER_IMAGE="$DOCKER_IMAGE" \
bash "$BUILD_SCRIPT" "$MESH_PLANES" "$MESH_SATS" "$LINK_DELAY"

python3 "$TOPOLOGY_PY" export-env \
  --mesh-planes "$MESH_PLANES" \
  --mesh-sats "$MESH_SATS" \
  --container-prefix "$CONTAINER_PREFIX" \
  --instance-name "$INSTANCE_NAME" \
  >"$META_ENV_PATH"

echo "meta_env=$META_ENV_PATH"
