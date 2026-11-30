#!/bin/bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

PlaneNum=${1:-3}
SatPerPlane=${2:-3}
delay=${3:-0ms}
count=${4:-10000}
jobs=${JOBS:-16}

sudo_true() {
  if [[ $(id -u) -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

sudo_true bash "$SCRIPT_DIR/build_constellation_parallel_netonly.sh" "$PlaneNum" "$SatPerPlane" "$delay"

sudo_true bash "$SCRIPT_DIR/bird_inject_routes.sh" install \
  --count "$count" \
  --jobs "$jobs" \
  --name-regex '^birdinj-.*$'

first="birdinj-S1_1"
if docker inspect "$first" >/dev/null 2>&1; then
  pid="$(docker inspect -f '{{.State.Pid}}' "$first" 2>/dev/null || echo 0)"
  if [[ "$pid" != "0" ]]; then
    sudo_true nsenter -t "$pid" -n ip -o -4 route show proto 42 2>/dev/null | head -n 5 || true
  fi
fi

sudo_true bash "$SCRIPT_DIR/bird_inject_routes.sh" status --jobs "$jobs" --name-regex '^birdinj-.*$' | head -n 20

sudo_true bash "$SCRIPT_DIR/bird_inject_routes.sh" remove --jobs "$jobs" --name-regex '^birdinj-.*$'

