#!/bin/bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-$(nproc)}
FS_JOBS=${FS_JOBS:-32}
DOCKER_TIMEOUT=${DOCKER_TIMEOUT:-30}

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network_sharpd"
CONFIG_DIR="$NETWORK_DIR/config"

LABEL_KEY="fpm"
LABEL_VAL="enabled"

echo "SCRIPT_DIR=$SCRIPT_DIR"
echo "CONFIG_DIR=$CONFIG_DIR"

mapfile -t CIDS < <(docker ps -aq --filter "label=${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || true)

if (( ${#CIDS[@]} == 0 )); then
  echo "[INFO] No containers found with label ${LABEL_KEY}=${LABEL_VAL}."
else
  echo "[INFO] Found ${#CIDS[@]} containers to clean."
fi

if (( ${#CIDS[@]} > 0 )); then
  echo "[INFO] Force-removing ${#CIDS[@]} containers (parallel batches)..."

  printf '%s\n' "${CIDS[@]}" \
    | xargs -r -n 20 -P "$DOCKER_JOBS" \
        timeout "$DOCKER_TIMEOUT" docker rm -f \
    >/dev/null 2>&1 || true

  echo "[INFO] Containers removed."
fi

if [[ -d /var/run/netns ]]; then
  echo "[INFO] Cleaning residual netns links..."
  # Pid-based netns entries often become dangling symlinks after containers exit.
  # `test -e` treats broken symlinks as missing, so clean numeric entries directly.
  find /var/run/netns -maxdepth 1 -name '[0-9]*' -print0 \
    | xargs -0 -r -P "$FS_JOBS" rm -f 2>/dev/null || true
fi

echo "[INFO] Cleaning config directories..."
if [[ -d "$CONFIG_DIR" ]]; then
  find "$CONFIG_DIR" -maxdepth 1 -type d \
    -regextype posix-extended -regex ".*/S[0-9]+_[0-9]+$" -print0 \
    | xargs -0 -r -P "$FS_JOBS" rm -rf 2>/dev/null || true
fi

rm -rf "$CONFIG_DIR/result" \
  "$CONFIG_DIR/selected_links.txt" \
  "$CONFIG_DIR/veth_links.txt" \
  "$CONFIG_DIR/constellation.conf" 2>/dev/null || true

echo "[INFO] Removing docker network (best-effort)..."
docker network ls --format '{{.Name}}' \
  | grep -E '^frr-mgmt($|-)' \
  | xargs -r docker network rm >/dev/null 2>&1 || true

echo "Done."
