#!/usr/bin/env bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-$(nproc)}
FS_JOBS=${FS_JOBS:-32}
DOCKER_TIMEOUT=${DOCKER_TIMEOUT:-30}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
BASE_CONFIG_DIR="$SCRIPT_DIR/config"

INSTANCE_NAME=${INSTANCE_NAME:-kernel-mesh}
LABEL_KEY=${LABEL_KEY:-fpm}
LABEL_VAL=${LABEL_VAL:-$INSTANCE_NAME}
MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"frr-mgmt-${INSTANCE_NAME}"}
CONFIG_DIR=${CONFIG_DIR:-"$BASE_CONFIG_DIR/$INSTANCE_NAME"}

echo "SCRIPT_DIR=$SCRIPT_DIR"
echo "CONFIG_DIR=$CONFIG_DIR"
echo "INSTANCE_NAME=$INSTANCE_NAME"
echo "LABEL=${LABEL_KEY}=${LABEL_VAL}"
echo "MGMT_NET_PREFIX=$MGMT_NET_PREFIX"

mapfile -t CIDS < <(docker ps -aq --filter "label=${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || true)
if (( ${#CIDS[@]} == 0 )); then
  echo "[INFO] No containers found with label ${LABEL_KEY}=${LABEL_VAL}."
else
  echo "[INFO] Found ${#CIDS[@]} containers to clean."
  printf '%s\n' "${CIDS[@]}" \
    | xargs -r -n 20 -P "$DOCKER_JOBS" timeout "$DOCKER_TIMEOUT" docker rm -f \
    >/dev/null 2>&1 || true
  echo "[INFO] Containers removed."
fi

if [[ -d /var/run/netns ]]; then
  found_ns=0
  for f in /var/run/netns/[0-9]*; do
    [[ -e "$f" ]] && { found_ns=1; break; }
  done
  if (( found_ns )); then
    echo "[INFO] Cleaning residual netns links..."
    find /var/run/netns -maxdepth 1 -name '[0-9]*' -print0 \
      | xargs -0 -r -P "$FS_JOBS" rm -f 2>/dev/null || true
  fi
fi

echo "[INFO] Cleaning kernel topology config directory..."
rm -rf "$CONFIG_DIR" 2>/dev/null || true

echo "[INFO] Removing docker networks (best effort)..."
mapfile -t mgmt_nets < <(docker network ls --format '{{.Name}}' 2>/dev/null | grep -E "^${MGMT_NET_PREFIX}($|-)" || true)
for net in "${mgmt_nets[@]}"; do
  [[ -z "$net" ]] && continue
  mapfile -t endpoints < <(docker network inspect "$net" -f '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null | tr ' ' '\n' | sed '/^$/d' || true)
  for endpoint in "${endpoints[@]}"; do
    [[ -z "$endpoint" ]] && continue
    timeout 10 docker network disconnect -f "$net" "$endpoint" >/dev/null 2>&1 || true
  done
  timeout 30 docker network rm "$net" >/dev/null 2>&1 || true
done

echo "Done."
