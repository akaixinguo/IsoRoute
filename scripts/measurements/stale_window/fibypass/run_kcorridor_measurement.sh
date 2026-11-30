#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
SHARE_DIR="$(cd "$SCRIPT_DIR/../share" && pwd)"
TOPOLOGY_PY="$SHARE_DIR/mesh_topology.py"

MODE="${1:-}"
OUTDIR="${2:-}"
RUNS="${3:-}"

INSTANCE_NAME="${INSTANCE_NAME:-fibypass-mesh}"
CONTAINER_PREFIX="${KCORRIDOR_CONTAINER_PREFIX:-${INSTANCE_NAME}-}"
PREPARE_FIRST="${PREPARE_FIRST:-1}"
BUILD_SUBDIR="${BUILD_SUBDIR:-build}"
META_ENV_PATH="${META_ENV_PATH:-}"
SRC_CONTAINER="${SRC_CONTAINER:-}"
DST_CONTAINER="${DST_CONTAINER:-}"
SRC_IP="${SRC_IP:-}"
DST_IP="${DST_IP:-}"
SRC_PORT="${SRC_PORT:-43003}"
DST_PORT="${DST_PORT:-43003}"
OLD_IF="${OLD_IF:-}"
NEW_IF="${NEW_IF:-}"
CANARY_PREFIX="${CANARY_PREFIX:-}"
CANARY_TABLE="${CANARY_TABLE:-254}"
RIB_CHECK_IF="${RIB_CHECK_IF:-}"
BASELINE_SETTLE_SEC="${BASELINE_SETTLE_SEC:-4}"
BASELINE_READY_TIMEOUT_SEC="${BASELINE_READY_TIMEOUT_SEC:-12}"
RIB_READY_TIMEOUT_SEC="${RIB_READY_TIMEOUT_SEC:-180}"
ROUTE_READY_TIMEOUT_SEC="${ROUTE_READY_TIMEOUT_SEC:-180}"
FAULT_STEPS="${FAULT_STEPS:-1}"

usage() {
  cat <<EOF
usage:
  sudo $0 single OUTDIR
  sudo $0 repeat OUTDIR RUNS

Convenience entry for the shared mesh(Grid+) FIBypass UDP stale-window test.

Defaults:
  KCORRIDOR_CONTAINER_PREFIX=$CONTAINER_PREFIX
  SRC_CONTAINER=$SRC_CONTAINER
  DST_CONTAINER=$DST_CONTAINER
  SRC_IP=$SRC_IP
  DST_IP=$DST_IP
  OLD_IF=$OLD_IF
  NEW_IF=$NEW_IF
  CANARY_PREFIX=$CANARY_PREFIX

Environment knobs:
  PREPARE_FIRST=1|0              run prepare_kcorridor_env.sh before measurement
  BUILD_SUBDIR                  default: $BUILD_SUBDIR
  META_ENV_PATH                 explicit mesh meta.env
  FAULT_STEPS                   default: $FAULT_STEPS
  SRC_PORT / DST_PORT            default: $SRC_PORT / $DST_PORT
  BASELINE_SETTLE_SEC            default: $BASELINE_SETTLE_SEC
  BASELINE_READY_TIMEOUT_SEC     default: $BASELINE_READY_TIMEOUT_SEC
  RIB_READY_TIMEOUT_SEC          default: $RIB_READY_TIMEOUT_SEC
  ROUTE_READY_TIMEOUT_SEC        default: $ROUTE_READY_TIMEOUT_SEC
EOF
}

if [[ "$MODE" == "-h" || "$MODE" == "--help" || -z "$MODE" ]]; then
  usage
  exit 0
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

# #region debug-point A:measurement-entry
report_debug_event() {
  local hypothesis_id="$1"
  local message="$2"
  local data_json="${3:-{}}"
  source .dbg/fibypass-lr-regression.env 2>/dev/null || {
    DEBUG_SERVER_URL="http://127.0.0.1:7777/event"
    DEBUG_SESSION_ID="fibypass-lr-regression"
  }
  python3 - "$DEBUG_SESSION_ID" "$hypothesis_id" "$message" "$data_json" <<'PY' \
  | curl -sS -X POST "$DEBUG_SERVER_URL" -H 'Content-Type: application/json' --data-binary @- >/dev/null 2>&1 || true
import json
import sys

session_id, hypothesis_id, message, data_json = sys.argv[1:]
payload = {
    "sessionId": session_id,
    "runId": "pre-fix",
    "hypothesisId": hypothesis_id,
    "location": "run_kcorridor_measurement.sh",
    "msg": message,
    "data": json.loads(data_json),
}
print(json.dumps(payload))
PY
}
# #endregion

resolve_meta_env() {
  if [[ -n "$META_ENV_PATH" ]]; then
    return 0
  fi
  META_ENV_PATH="$OUTDIR/$BUILD_SUBDIR/meta.env"
}

load_mesh_defaults() {
  while IFS='=' read -r key value; do
    [[ -n "$key" ]] || continue
    case "$key" in
      source_container) [[ -n "$SRC_CONTAINER" ]] || SRC_CONTAINER="$value" ;;
      target_container) [[ -n "$DST_CONTAINER" ]] || DST_CONTAINER="$value" ;;
      source_ip) [[ -n "$SRC_IP" ]] || SRC_IP="$value" ;;
      target_ip) [[ -n "$DST_IP" ]] || DST_IP="$value" ;;
      old_if) [[ -n "$OLD_IF" ]] || OLD_IF="$value" ;;
      new_if) [[ -n "$NEW_IF" ]] || NEW_IF="$value" ;;
      canary_prefix) [[ -n "$CANARY_PREFIX" ]] || CANARY_PREFIX="$value" ;;
      rib_check_if) [[ -n "$RIB_CHECK_IF" ]] || RIB_CHECK_IF="$value" ;;
      fault_node_a) export FAULT_NODE_A="$value" ;;
      fault_node_b) export FAULT_NODE_B="$value" ;;
      fault_dev_a) export FAULT_DEV_A="$value" ;;
      fault_dev_b) export FAULT_DEV_B="$value" ;;
    esac
  done < <(python3 "$TOPOLOGY_PY" export-env --meta-env "$META_ENV_PATH")
}

case "$MODE" in
  single)
    if [[ -z "$OUTDIR" ]]; then
      echo "single mode requires OUTDIR" >&2
      usage >&2
      exit 1
    fi
    ;;
  repeat)
    if [[ -z "$OUTDIR" || -z "$RUNS" ]]; then
      echo "repeat mode requires OUTDIR and RUNS" >&2
      usage >&2
      exit 1
    fi
    if ! [[ "$RUNS" =~ ^[0-9]+$ ]] || (( RUNS <= 0 )); then
      echo "RUNS must be a positive integer" >&2
      exit 1
    fi
    ;;
  *)
    echo "unknown mode: $MODE" >&2
    usage >&2
    exit 1
    ;;
esac

resolve_meta_env

if [[ "$PREPARE_FIRST" == "1" ]]; then
  BUILD_OUT_DIR="$(dirname "$META_ENV_PATH")" \
  INSTANCE_NAME="$INSTANCE_NAME" \
  KCORRIDOR_CONTAINER_PREFIX="$CONTAINER_PREFIX" \
  META_ENV_PATH="$META_ENV_PATH" \
  bash "$SCRIPT_DIR/prepare_kcorridor_env.sh"
fi

[[ -f "$META_ENV_PATH" ]] || { echo "missing meta.env: $META_ENV_PATH" >&2; exit 1; }
load_mesh_defaults

SRC_PID="$(docker inspect -f '{{.State.Pid}}' "$SRC_CONTAINER")"
DST_PID="$(docker inspect -f '{{.State.Pid}}' "$DST_CONTAINER")"

if [[ -z "$SRC_PID" || "$SRC_PID" == "0" ]]; then
  echo "failed to resolve source pid for $SRC_CONTAINER" >&2
  exit 1
fi
if [[ -z "$DST_PID" || "$DST_PID" == "0" ]]; then
  echo "failed to resolve destination pid for $DST_CONTAINER" >&2
  exit 1
fi

export KCORRIDOR_CONTAINER_PREFIX="$CONTAINER_PREFIX"
export META_ENV_PATH
export RESET_BASELINE_CMD="env META_ENV_PATH=$META_ENV_PATH FAULT_NODE_A=$FAULT_NODE_A FAULT_NODE_B=$FAULT_NODE_B FAULT_DEV_A=$FAULT_DEV_A FAULT_DEV_B=$FAULT_DEV_B EXPECTED_IF=$RIB_CHECK_IF SRC_CONTAINER=$SRC_CONTAINER DST_CONTAINER=$DST_CONTAINER CANARY_PREFIX=$CANARY_PREFIX python3 $SCRIPT_DIR/restore_kcorridor_baseline.py"
export TRIGGER_CMD="env META_ENV_PATH=$META_ENV_PATH FAULT_NODE_A=$FAULT_NODE_A FAULT_NODE_B=$FAULT_NODE_B FAULT_DEV_A=$FAULT_DEV_A FAULT_DEV_B=$FAULT_DEV_B bash $SCRIPT_DIR/fault_kcorridor.sh $FAULT_STEPS"
export CANARY_TABLE
export RIB_CHECK_IF
export BASELINE_SETTLE_SEC
export BASELINE_READY_TIMEOUT_SEC
export RIB_READY_TIMEOUT_SEC
export ROUTE_READY_TIMEOUT_SEC

mkdir -p "$OUTDIR"

report_debug_event "A" "[DEBUG] measurement entry" "$(python3 - "$MODE" "$OUTDIR" "$SRC_CONTAINER" "$DST_CONTAINER" "$SRC_IP" "$DST_IP" "$OLD_IF" "$NEW_IF" "$CANARY_PREFIX" "$RIB_CHECK_IF" "${RUNS:-}" <<'PY'
import json
print(json.dumps({
    "mode": __import__("sys").argv[1],
    "outdir": __import__("sys").argv[2],
    "src_container": __import__("sys").argv[3],
    "dst_container": __import__("sys").argv[4],
    "src_ip": __import__("sys").argv[5],
    "dst_ip": __import__("sys").argv[6],
    "old_if": __import__("sys").argv[7],
    "new_if": __import__("sys").argv[8],
    "canary_prefix": __import__("sys").argv[9],
    "rib_check_if": __import__("sys").argv[10],
    "runs": __import__("sys").argv[11],
}))
PY
)"

if [[ "$MODE" == "single" ]]; then
  if [[ -n "$RESET_BASELINE_CMD" ]]; then
    bash -lc "$RESET_BASELINE_CMD" >"$OUTDIR/reset_before.log" 2>&1
    sleep "$BASELINE_SETTLE_SEC"
  fi
  bash "$SCRIPT_DIR/run_canary_cp_dp_test.sh" \
    "$OUTDIR" "$SRC_PID" "$DST_PID" "$SRC_IP" "$DST_IP" "$SRC_PORT" "$DST_PORT" "$OLD_IF" "$NEW_IF" "$CANARY_PREFIX"
else
  bash "$SCRIPT_DIR/run_canary_cp_dp_repeat.sh" \
    "$OUTDIR" "$RUNS" "$SRC_PID" "$DST_PID" "$SRC_IP" "$DST_IP" "$SRC_PORT" "$DST_PORT" "$OLD_IF" "$NEW_IF" "$CANARY_PREFIX"
fi
