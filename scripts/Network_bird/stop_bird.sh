#!/bin/bash
set -e

CONTAINER_PREFIX=${CONTAINER_PREFIX:-"^bird-S"}
MAX_PARALLEL=${MAX_PARALLEL:-8}

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}Error: This script must be run as root (sudo).${NC}"
  exit 1
fi

mapfile -t TARGET_CONTAINERS < <(docker ps --format '{{.Names}}' | grep "$CONTAINER_PREFIX" | sort)
count=${#TARGET_CONTAINERS[@]}

if [ "$count" -eq 0 ]; then
  echo -e "${YELLOW}No containers found matching '$CONTAINER_PREFIX'.${NC}"
  exit 0
fi

stop_bird() {
  local container=$1
  local outfile=$2

  if docker exec "$container" sh -c '
    if command -v birdc >/dev/null 2>&1; then
      birdc -q "shutdown" >/dev/null 2>&1 || birdc -q "down" >/dev/null 2>&1 || true
    fi

    pid=""
    pid="$(pidof bird 2>/dev/null || true)"
    if [ -z "$pid" ]; then
      pid="$(ps 2>/dev/null | awk '"'"'$5=="bird"{print $1}'"'"' | tr "\n" " " || true)"
    fi

    if [ -n "$pid" ]; then
      kill -TERM $pid 2>/dev/null || true
      sleep 0.5
      kill -KILL $pid 2>/dev/null || true
    fi

    exit 0
  ' >/dev/null 2>&1; then
    echo -e "  ${GREEN}[OK]${NC}   $container" > "$outfile"
  else
    echo -e "  ${RED}[FAIL]${NC} $container (Exit Code: $?)" > "$outfile"
  fi
}

echo -e "${BLUE}[Stopping]${NC} Stopping BIRD service (parallelism: $MAX_PARALLEL)..."

running=0
for i in "${!TARGET_CONTAINERS[@]}"; do
  container="${TARGET_CONTAINERS[$i]}"
  outfile=$(printf "%s/%03d_%s.out" "$TEMP_DIR" "$i" "$container")
  while [ "$running" -ge "$MAX_PARALLEL" ]; do
    wait -n 2>/dev/null || sleep 0.01
    running=$((running - 1))
  done
  stop_bird "$container" "$outfile" &
  running=$((running + 1))
done
wait

success=0
fail=0
for outfile in $(ls "$TEMP_DIR"/*.out 2>/dev/null | sort); do
  cat "$outfile"
  if grep -q "\[OK\]" "$outfile"; then
    success=$((success + 1))
  else
    fail=$((fail + 1))
  fi
done

echo -e "${GREEN}========================================${NC}"
echo -e "Completed: ${GREEN}$success success${NC}, ${RED}$fail failed${NC}"
