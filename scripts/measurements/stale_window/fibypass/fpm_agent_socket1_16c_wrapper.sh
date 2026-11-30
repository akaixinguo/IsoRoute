#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_DIR="$(cd -- "$SCRIPT_DIR/../../../.." && pwd -P)"
AGENT_BIN="$PROJECT_DIR/bin/fpm-agent"

exec env \
  FPM_AGENT_GOMAXPROCS=16 \
  FPM_AGENT_WORKER_AFFINITY=socket1 \
  FPM_AGENT_EXECUTOR_AFFINITY=socket1 \
  "$AGENT_BIN" --executors 16 "$@"
