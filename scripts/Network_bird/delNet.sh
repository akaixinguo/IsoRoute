#!/bin/bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-8}
FS_JOBS=${FS_JOBS:-32}
DOCKER_TIMEOUT=${DOCKER_TIMEOUT:-300}

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network_bird"
CONFIG_DIR="$NETWORK_DIR/config"

LABEL_KEY=${LABEL_KEY:-"bird"}
LABEL_VAL=${LABEL_VAL:-"enabled"}
MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"bird-mgmt"}

docker_ready() {
  command -v docker >/dev/null 2>&1 || return 1
  docker info >/dev/null 2>&1 || return 1
  return 0
}

echo "[1/4] Cleaning /var/run/netns numeric links..."
if [[ -d /var/run/netns ]]; then
  find /var/run/netns -maxdepth 1 -type l -regextype posix-extended -regex '.*/[0-9]+' -print0 \
    | xargs -0 -r -P "$FS_JOBS" -n 1 bash -c '
      f="$1"
      base="$(basename "$f")"
      target="$(readlink -f "$f" 2>/dev/null || true)"
      if [[ -z "$target" || ! -e "/proc/$base" || "$target" != "/proc/$base/ns/net" ]]; then
        rm -f "$f" 2>/dev/null || true
      fi
    ' _ || true
fi

if docker_ready; then
  echo "[2/4] Removing docker containers (label ${LABEL_KEY}=${LABEL_VAL})..."
  mapfile -t CIDS < <(docker ps -aq --filter "label=${LABEL_KEY}=${LABEL_VAL}" || true)
  echo "containers=${#CIDS[@]}"
  if (( ${#CIDS[@]} > 0 )); then
    printf '%s\0' "${CIDS[@]}" \
      | xargs -0 -r -n 50 -P "$DOCKER_JOBS" timeout "$DOCKER_TIMEOUT" docker rm -f >/dev/null 2>&1 || true
  fi

  echo "[3/4] Removing docker networks (${MGMT_NET_PREFIX}*)..."
  {
    docker network ls --format '{{.Name}}' 2>/dev/null \
      | grep -E "^${MGMT_NET_PREFIX}($|-)" \
      | xargs -r docker network rm >/dev/null 2>&1
  } || true
else
  echo "[2/4] Docker daemon not available; skip docker cleanup."
  echo "[3/4] Docker daemon not available; skip docker network cleanup."
fi

echo "[4/4] Removing generated config files..."
if [[ -d "$CONFIG_DIR" ]]; then
  find "$CONFIG_DIR" -maxdepth 1 -type d \
    -regextype posix-extended -regex ".*/S[0-9]+_[0-9]+$" -print0 \
  | xargs -0 -r -P "$FS_JOBS" rm -rf || true
fi

rm -rf "$CONFIG_DIR/result" 2>/dev/null || true
rm -f "$CONFIG_DIR/veth_links.txt" "$CONFIG_DIR/constellation.conf" 2>/dev/null || true

echo "Done."
