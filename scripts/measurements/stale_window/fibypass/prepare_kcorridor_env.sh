#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
SHARE_DIR="$(cd "$SCRIPT_DIR/../share" && pwd)"
BUILD_MESH_SCRIPT="$SHARE_DIR/build_mesh_topology.sh"
TOPOLOGY_PY="$SHARE_DIR/mesh_topology.py"
ENABLE_FPM_SCRIPT="$PROJECT_DIR/scripts/Network/enable_frr_FPM.sh"

OUT_ARG="${1:-}"
BUILD_OUT_DIR="${BUILD_OUT_DIR:-/tmp/fibypass_mesh_build}"
BUILD_TOPOLOGY_FIRST="${BUILD_TOPOLOGY_FIRST:-1}"
INSTANCE_NAME="${INSTANCE_NAME:-fibypass-mesh}"
CONTAINER_PREFIX="${KCORRIDOR_CONTAINER_PREFIX:-${INSTANCE_NAME}-}"
TARGET_LABEL="${TARGET_LABEL:-fpm=${INSTANCE_NAME}}"
DOCKER_NETWORK="${FPM_AGENT_DOCKER_NETWORK:-frr-mgmt-${INSTANCE_NAME}}"
MESH_PLANES="${MESH_PLANES:-5}"
MESH_SATS="${MESH_SATS:-5}"
LINK_DELAY="${LINK_DELAY:-0ms}"
DOCKER_IMAGE="${DOCKER_IMAGE:-frr-ospf-nflood-nage-nkrnl:v3.0}"
META_ENV_PATH="${META_ENV_PATH:-}"
AGENT_BIN="${AGENT_BIN:-$PROJECT_DIR/bin/fpm-agent}"
AGENT_LOG="${AGENT_LOG:-/dev/null}"
ADMIN_URL="${AGENT_ADMIN_URL:-http://127.0.0.1:2621}"
ADMIN_READY_TIMEOUT_SEC="${ADMIN_READY_TIMEOUT_SEC:-20}"
VERIFY_UDP="${VERIFY_UDP:-1}"
VERIFY_SRC_CONTAINER="${VERIFY_SRC_CONTAINER:-}"
VERIFY_DST_CONTAINER="${VERIFY_DST_CONTAINER:-}"
VERIFY_SRC_IP="${VERIFY_SRC_IP:-}"
VERIFY_DST_IP="${VERIFY_DST_IP:-}"
VERIFY_UDP_PORT="${VERIFY_UDP_PORT:-5001}"
VERIFY_UDP_DURATION_SEC="${VERIFY_UDP_DURATION_SEC:-1.5}"
VERIFY_UDP_INTERVAL_SEC="${VERIFY_UDP_INTERVAL_SEC:-0.005}"
VERIFY_UDP_MIN_PACKETS="${VERIFY_UDP_MIN_PACKETS:-20}"

usage() {
  cat <<EOF
usage: sudo $0

Prepare the shared mesh(Grid+) FIBypass runtime for UDP stale-window measurements.

Steps:
  1. optionally build the shared mesh topology
  2. rebuild /sys/fs/bpf/fpm_agent
  3. restart fpm-agent and verify full-mode
  4. re-attach router tc programs for containers matching TARGET_LABEL
  5. restore the mesh fault baseline
  6. optionally verify a minimal UDP baseline probe

Environment knobs:
  BUILD_OUT_DIR                default: $BUILD_OUT_DIR
  BUILD_TOPOLOGY_FIRST         default: $BUILD_TOPOLOGY_FIRST
  META_ENV_PATH                default: $META_ENV_PATH
  INSTANCE_NAME                default: $INSTANCE_NAME
  TARGET_LABEL                 default: $TARGET_LABEL
  FPM_AGENT_DOCKER_NETWORK     default: $DOCKER_NETWORK
  KCORRIDOR_CONTAINER_PREFIX   default: $CONTAINER_PREFIX
  MESH_PLANES / MESH_SATS      default: $MESH_PLANES / $MESH_SATS
  LINK_DELAY                   default: $LINK_DELAY
  DOCKER_IMAGE                 default: $DOCKER_IMAGE
  AGENT_LOG                    default: $AGENT_LOG
  VERIFY_UDP                   default: $VERIFY_UDP
  VERIFY_UDP_PORT              default: $VERIFY_UDP_PORT
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ -n "$OUT_ARG" ]]; then
  BUILD_OUT_DIR="$OUT_ARG"
fi
if [[ -z "$META_ENV_PATH" ]]; then
  META_ENV_PATH="$BUILD_OUT_DIR/meta.env"
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

if [[ ! -x "$AGENT_BIN" ]]; then
  echo "agent binary not found or not executable: $AGENT_BIN" >&2
  exit 1
fi

# #region debug-point B:debug-helper
debug_emit() {
  local hypothesis_id="$1"
  local msg="$2"
  local data_json="${3:-{}}"
  local env_file=".dbg/fibypass-mesh-baseline.env"
  local debug_url="http://127.0.0.1:7777/event"
  local debug_session="fibypass-mesh-baseline"
  local debug_run="${DEBUG_RUN_ID:-pre-fix}"
  if [[ -f "$env_file" ]]; then
    # shellcheck disable=SC1090
    source "$env_file" 2>/dev/null || true
    debug_url="${DEBUG_SERVER_URL:-$debug_url}"
    debug_session="${DEBUG_SESSION_ID:-$debug_session}"
  fi
  python3 - "$debug_url" "$debug_session" "$debug_run" "$hypothesis_id" "$msg" "$data_json" <<'PY' >/dev/null 2>&1 || true
import json
import sys
import urllib.request

url, session_id, run_id, hypothesis_id, msg, data_json = sys.argv[1:]
payload = {
    "sessionId": session_id,
    "runId": run_id,
    "hypothesisId": hypothesis_id,
    "location": "prepare_kcorridor_env.sh",
    "msg": f"[DEBUG] {msg}",
    "data": json.loads(data_json),
}
urllib.request.urlopen(
    urllib.request.Request(
        url,
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
    ),
    timeout=2,
).read()
PY
}
# #endregion

load_mesh_defaults() {
  if [[ ! -f "$META_ENV_PATH" ]]; then
    echo "missing meta.env: $META_ENV_PATH" >&2
    exit 1
  fi
  while IFS='=' read -r key value; do
    [[ -n "$key" ]] || continue
    case "$key" in
      source_container) [[ -n "$VERIFY_SRC_CONTAINER" ]] || VERIFY_SRC_CONTAINER="$value" ;;
      target_container) [[ -n "$VERIFY_DST_CONTAINER" ]] || VERIFY_DST_CONTAINER="$value" ;;
      source_ip) [[ -n "$VERIFY_SRC_IP" ]] || VERIFY_SRC_IP="$value" ;;
      target_ip) [[ -n "$VERIFY_DST_IP" ]] || VERIFY_DST_IP="$value" ;;
      fault_node_a) export FAULT_NODE_A="$value" ;;
      fault_node_b) export FAULT_NODE_B="$value" ;;
      fault_dev_a) export FAULT_DEV_A="$value" ;;
      fault_dev_b) export FAULT_DEV_B="$value" ;;
      rib_check_if) export EXPECTED_IF="$value" ;;
      canary_prefix) export CANARY_PREFIX="$value" ;;
      target_label) TARGET_LABEL="${TARGET_LABEL:-$value}" ;;
    esac
  done < <(python3 "$TOPOLOGY_PY" export-env --meta-env "$META_ENV_PATH")
}

cd "$PROJECT_DIR"

# #region debug-point F:resolved-paths
debug_emit "F" "prepare path inputs resolved" "{\"out_arg\":\"$OUT_ARG\",\"build_out_dir\":\"$BUILD_OUT_DIR\",\"meta_env_path\":\"$META_ENV_PATH\",\"build_topology_first\":\"$BUILD_TOPOLOGY_FIRST\"}"
# #endregion

wait_for_full_mode() {
  local deadline
  deadline="$(python3 - "$ADMIN_READY_TIMEOUT_SEC" <<'PY'
import sys
import time
print(time.monotonic_ns() + int(float(sys.argv[1]) * 1_000_000_000))
PY
)"
  while true; do
    local payload
    payload="$(curl -fsS "$ADMIN_URL/admin/fib" 2>/dev/null || true)"
    if [[ -n "$payload" && "$payload" != *'"mode":"log-only"'* && "$payload" != *'"mode": "log-only"'* ]] \
      && ss -ltn '( sport = :2620 )' 2>/dev/null | grep -q ':2620'
    then
      return 0
    fi
    if python3 - "$deadline" <<'PY'
import sys
import time
raise SystemExit(0 if time.monotonic_ns() > int(sys.argv[1]) else 1)
PY
    then
      echo "agent did not reach full-mode before timeout" >&2
      if [[ -f "$AGENT_LOG" ]]; then
        echo "--- $AGENT_LOG ---" >&2
        tail -n 20 "$AGENT_LOG" >&2 || true
      fi
      return 1
    fi
    sleep 0.5
  done
}

wait_for_ports_released() {
  local deadline
  deadline="$(python3 - <<'PY'
import time
print(time.monotonic_ns() + 10_000_000_000)
PY
)"
  while true; do
    if ! ss -ltn '( sport = :2620 or sport = :2621 )' 2>/dev/null | grep -qE ':(2620|2621)\b'; then
      return 0
    fi
    if python3 - "$deadline" <<'PY'
import sys
import time
raise SystemExit(0 if time.monotonic_ns() > int(sys.argv[1]) else 1)
PY
    then
      echo "ports 2620/2621 did not release before timeout" >&2
      ss -ltnp '( sport = :2620 or sport = :2621 )' 2>/dev/null >&2 || true
      return 1
    fi
    sleep 0.5
  done
}

verify_udp_baseline() {
  local send_file recv_file recv_pid sent recv
  send_file="$(mktemp /tmp/kcorr-send.XXXXXX)"
  recv_file="$(mktemp /tmp/kcorr-recv.XXXXXX)"
  trap 'rm -f "$send_file" "$recv_file"' RETURN

  (
    docker exec "$VERIFY_DST_CONTAINER" python3 -u -c '
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("'"$VERIFY_DST_IP"'", '"$VERIFY_UDP_PORT"'))
s.settimeout(0.5)
count = 0
end = time.time() + 3.0
while time.time() < end:
    try:
        s.recvfrom(2048)
        count += 1
    except socket.timeout:
        pass
print(count)
' >"$recv_file"
  ) &
  recv_pid="$!"
  sleep 0.5

  docker exec "$VERIFY_SRC_CONTAINER" python3 -u -c '
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("'"$VERIFY_SRC_IP"'", '"$VERIFY_UDP_PORT"'))
count = 0
end = time.time() + '"$VERIFY_UDP_DURATION_SEC"'
while time.time() < end:
    s.sendto(b"x" * 64, ("'"$VERIFY_DST_IP"'", '"$VERIFY_UDP_PORT"'))
    count += 1
    time.sleep('"$VERIFY_UDP_INTERVAL_SEC"')
print(count)
' >"$send_file"

  wait "$recv_pid"

  sent="$(tr -d '\n\r' <"$send_file")"
  recv="$(tr -d '\n\r' <"$recv_file")"
  echo "minimal UDP baseline: sent=$sent recv=$recv"
  # #region debug-point D:verify-udp
  debug_emit "D" "mesh verify udp baseline result" "{\"verify_src_container\":\"$VERIFY_SRC_CONTAINER\",\"verify_dst_container\":\"$VERIFY_DST_CONTAINER\",\"sent\":\"$sent\",\"recv\":\"$recv\"}"
  # #endregion

  if ! [[ "$sent" =~ ^[0-9]+$ && "$recv" =~ ^[0-9]+$ ]]; then
    echo "invalid UDP verification output" >&2
    return 1
  fi
  if (( recv < VERIFY_UDP_MIN_PACKETS )); then
    echo "minimal UDP baseline failed: recv=$recv min_required=$VERIFY_UDP_MIN_PACKETS" >&2
    return 1
  fi
}

if [[ "$BUILD_TOPOLOGY_FIRST" == "1" ]]; then
  echo "[0/5] build shared mesh topology"
  INSTANCE_NAME="$INSTANCE_NAME" \
  CONTAINER_PREFIX="$CONTAINER_PREFIX" \
  MESH_PLANES="$MESH_PLANES" \
  MESH_SATS="$MESH_SATS" \
  LINK_DELAY="$LINK_DELAY" \
  DOCKER_IMAGE="$DOCKER_IMAGE" \
  CLEAN_FIRST=1 \
  bash "$BUILD_MESH_SCRIPT" "$BUILD_OUT_DIR"
fi

load_mesh_defaults

echo "[1/5] setup-bpf"
bash "$PROJECT_DIR/scripts/setup-bpf.sh"

echo "[2/5] restart agent"
pids="$(pgrep -f '[f]pm-agent' || true)"
if [[ -n "$pids" ]]; then
  kill -9 $pids || true
fi
fuser -k 2620/tcp 2621/tcp >/dev/null 2>&1 || true
wait_for_ports_released
rm -f "$AGENT_LOG"
env \
  FPM_AGENT_DOCKER_NETWORK="$DOCKER_NETWORK" \
  FPM_AGENT_DOCKER_LABEL="$TARGET_LABEL" \
  nohup "$AGENT_BIN" >"$AGENT_LOG" 2>&1 </dev/null &
sleep 1
wait_for_full_mode
# #region debug-point B:agent-ready
debug_emit "B" "agent full-mode ready" "{\"target_label\":\"$TARGET_LABEL\",\"docker_network\":\"$DOCKER_NETWORK\",\"admin_url\":\"$ADMIN_URL\"}"
# #endregion

echo "[3/6] enable FRR FPM"
ENABLE_FPM_LOG="$(mktemp /tmp/fibypass-enable-fpm.XXXXXX.log)"
CONTAINER_PREFIX="^${CONTAINER_PREFIX}S" \
MGMT_NET_PREFIX="${DOCKER_NETWORK}" \
MAX_PARALLEL="${MAX_PARALLEL:-16}" \
  bash "$ENABLE_FPM_SCRIPT" | tee "$ENABLE_FPM_LOG"
# #region debug-point A:enable-fpm
debug_emit "A" "enable_frr_FPM finished" "$(python3 - "$ENABLE_FPM_LOG" <<'PY'
import json
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text(encoding="utf-8")
print(json.dumps({
    "ok_count": text.count("[OK]"),
    "fail_count": text.count("[FAIL]"),
}))
PY
)"
# #endregion

echo "[4/6] auto-attach router tc"
TARGET_LABEL="$TARGET_LABEL" MAX_PARALLEL="${MAX_PARALLEL:-16}" \
  bash "$PROJECT_DIR/scripts/Network/auto-attach-bpf_parallel.sh"

echo "[5/6] restore strict baseline"
META_ENV_PATH="$META_ENV_PATH" \
SRC_CONTAINER="$VERIFY_SRC_CONTAINER" \
DST_CONTAINER="$VERIFY_DST_CONTAINER" \
  python3 "$SCRIPT_DIR/restore_kcorridor_baseline.py"
# #region debug-point C:baseline-state
debug_emit "C" "baseline restore completed" "$(python3 - "$VERIFY_SRC_CONTAINER" "$VERIFY_SRC_IP" "$VERIFY_DST_IP" <<'PY'
import json
import subprocess
import sys

container, src_ip, dst_ip = sys.argv[1:]
route = subprocess.run(
    ["docker", "exec", container, "ip", "route", "get", dst_ip, "from", src_ip],
    text=True,
    capture_output=True,
    check=False,
)
maps = subprocess.run(
    ["bpftool", "-j", "map", "dump", "pinned", "/sys/fs/bpf/fpm_agent/inner_fib_map"],
    text=True,
    capture_output=True,
    check=False,
)
print(json.dumps({
    "route_get": (route.stdout or route.stderr).strip(),
    "inner_fib_map_dump_prefix": (maps.stdout or maps.stderr)[:400],
}))
PY
)"
# #endregion

echo "[6/6] verify runtime"
if [[ "$VERIFY_UDP" == "1" ]]; then
  verify_udp_baseline
else
  echo "minimal UDP verification skipped"
fi

echo "mesh FIBypass runtime ready"
