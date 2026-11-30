#!/usr/bin/env bash
set -euo pipefail

k="${1:-1}"
FAULT_NODE_A="${FAULT_NODE_A:-}"
FAULT_NODE_B="${FAULT_NODE_B:-}"
FAULT_DEV_A="${FAULT_DEV_A:-}"
FAULT_DEV_B="${FAULT_DEV_B:-}"

[[ -n "$FAULT_NODE_A" ]] || { echo "missing FAULT_NODE_A" >&2; exit 2; }
[[ -n "$FAULT_NODE_B" ]] || { echo "missing FAULT_NODE_B" >&2; exit 2; }
[[ -n "$FAULT_DEV_A" ]] || { echo "missing FAULT_DEV_A" >&2; exit 2; }
[[ -n "$FAULT_DEV_B" ]] || { echo "missing FAULT_DEV_B" >&2; exit 2; }
[[ "$k" =~ ^[0-9]+$ ]] || { echo "unsupported k=$k" >&2; exit 2; }

if [[ -n "${TRIGGER_PRIME_CMD:-}" ]]; then
  bash -lc "$TRIGGER_PRIME_CMD"
fi

docker exec "$FAULT_NODE_A" ip link set dev "$FAULT_DEV_A" down
docker exec "$FAULT_NODE_B" ip link set dev "$FAULT_DEV_B" down
