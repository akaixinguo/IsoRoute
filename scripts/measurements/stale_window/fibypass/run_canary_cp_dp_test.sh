#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 10 ]]; then
  echo "usage: $0 OUTDIR SRC_PID DST_PID SRC_IP DST_IP SRC_PORT DST_PORT OLD_IF NEW_IF CANARY_PREFIX" >&2
  exit 1
fi

OUTDIR="$1"
SRC_PID="$2"
DST_PID="$3"
SRC_IP="$4"
DST_IP="$5"
SRC_PORT="$6"
DST_PORT="$7"
OLD_IF="$8"
NEW_IF="$9"
CANARY_PREFIX="${10}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHARE_DIR="$(cd "$SCRIPT_DIR/../share" && pwd)"
PIN_PATH="${PIN_PATH:-/sys/fs/bpf/fpm_canary}"
ADMIN_URL="${AGENT_ADMIN_URL:-http://127.0.0.1:2621}"
CANARY_TABLE="${CANARY_TABLE:-}"
CANARY_PROTOCOLS="${CANARY_PROTOCOLS:-11,188,196}"
TRIGGER_CMD="${TRIGGER_CMD:-}"
RIB_CHECK_IF="${RIB_CHECK_IF:-}"
RIB_READY_TIMEOUT_SEC="${RIB_READY_TIMEOUT_SEC:-120}"
RIB_READY_POLL_SEC="${RIB_READY_POLL_SEC:-0.2}"
RIB_POLL_INTERVAL_MS="${RIB_POLL_INTERVAL_MS:-20}"

if [[ -z "$TRIGGER_CMD" ]]; then
  echo "TRIGGER_CMD is required" >&2
  exit 1
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

# #region debug-point B:prefault-rib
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
print(json.dumps({
    "sessionId": session_id,
    "runId": "pre-fix",
    "hypothesisId": hypothesis_id,
    "location": "run_canary_cp_dp_test.sh",
    "msg": message,
    "data": json.loads(data_json),
}))
PY
}
# #endregion

mkdir -p "$OUTDIR"

lookup_rib_selected_if() {
  local pid="$1"
  local payload
  payload="$(nsenter -t "$pid" -m -n vtysh -c "show ip route $CANARY_PREFIX json" 2>/dev/null || true)"
  python3 - "$CANARY_PREFIX" "$payload" <<'PY'
import json
import sys

prefix = sys.argv[1]
raw = sys.argv[2]
try:
    payload = json.loads(raw)
except Exception:
    print("")
    raise SystemExit(0)

entries = payload.get(prefix) or []
for route in entries:
    if not route.get("selected"):
        continue
    for nh in route.get("nexthops") or []:
        if nh.get("active") and nh.get("interfaceName"):
            print(nh["interfaceName"])
            raise SystemExit(0)
print("")
PY
}

wait_for_rib_baseline() {
  if [[ -z "$RIB_CHECK_IF" ]]; then
    printf '{"expected_if":"","selected_if":"","ok":true,"skipped":true}\n' >"$OUTDIR/prefault_rib_check.json"
    return 0
  fi
  local deadline_ns
  deadline_ns="$(python3 - "$RIB_READY_TIMEOUT_SEC" <<'PY'
import sys
import time
print(time.monotonic_ns() + int(float(sys.argv[1]) * 1_000_000_000))
PY
)"
  while true; do
    local selected_if
    selected_if="$(lookup_rib_selected_if "$SRC_PID" || true)"
    if [[ "$selected_if" == "$RIB_CHECK_IF" ]]; then
      printf '{"expected_if":"%s","selected_if":"%s","ok":true}\n' "$RIB_CHECK_IF" "$selected_if" >"$OUTDIR/prefault_rib_check.json"
      report_debug_event "B" "[DEBUG] prefault rib ready" "$(python3 - "$OUTDIR/prefault_rib_check.json" "$SRC_IP" "$DST_IP" "$OLD_IF" "$NEW_IF" <<'PY'
import json
import sys
with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    payload = json.load(fh)
payload.update({
    "src_ip": sys.argv[2],
    "dst_ip": sys.argv[3],
    "old_if": sys.argv[4],
    "new_if": sys.argv[5],
})
print(json.dumps(payload))
PY
)"
      return 0
    fi
    if python3 - "$deadline_ns" <<'PY'
import sys
import time
raise SystemExit(0 if time.monotonic_ns() > int(sys.argv[1]) else 1)
PY
    then
      printf '{"expected_if":"%s","selected_if":"%s","ok":false}\n' "$RIB_CHECK_IF" "${selected_if:-}" >"$OUTDIR/prefault_rib_check.json"
      report_debug_event "B" "[DEBUG] prefault rib timeout" "$(python3 - "$OUTDIR/prefault_rib_check.json" "$SRC_IP" "$DST_IP" "$OLD_IF" "$NEW_IF" <<'PY'
import json
import sys
with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    payload = json.load(fh)
payload.update({
    "src_ip": sys.argv[2],
    "dst_ip": sys.argv[3],
    "old_if": sys.argv[4],
    "new_if": sys.argv[5],
})
print(json.dumps(payload))
PY
)"
      echo "baseline RIB not restored: expected $RIB_CHECK_IF got ${selected_if:-<none>}" >&2
      return 1
    fi
    sleep "$RIB_READY_POLL_SEC"
  done
}

cleanup() {
  set +e
  if [[ -n "${RIB_POLL_PID:-}" ]]; then
    kill "$RIB_POLL_PID" 2>/dev/null || true
    wait "$RIB_POLL_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

curl -fsS --get \
  --data-urlencode "prefix=$CANARY_PREFIX" \
  --data-urlencode "protocols=$CANARY_PROTOCOLS" \
  --data-urlencode "pid=$SRC_PID" \
  ${CANARY_TABLE:+--data-urlencode "table=$CANARY_TABLE"} \
  "$ADMIN_URL/admin/canary/configure" \
  >"$OUTDIR/canary_configure.json"
curl -fsS "$ADMIN_URL/admin/canary/reset" >"$OUTDIR/canary_reset.txt"

wait_for_rib_baseline

python3 "$SCRIPT_DIR/poll_zebra_rib.py" \
  --pid "$SRC_PID" \
  --prefix "$CANARY_PREFIX" \
  --old-if "$OLD_IF" \
  --new-if "$NEW_IF" \
  --poll-interval-ms "$RIB_POLL_INTERVAL_MS" \
  --outdir "$OUTDIR" \
  >"$OUTDIR/rib_poll.stdout.json" 2>"$OUTDIR/rib_poll.log" &
RIB_POLL_PID="$!"

cat >"$OUTDIR/pre_trigger_hook.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "${CANARY_TABLE}" ]]; then
  curl -fsS --get \\
    --data-urlencode "pid=$SRC_PID" \\
    --data-urlencode "table=$CANARY_TABLE" \\
    "$ADMIN_URL/admin/profile/enable" \\
    >"$OUTDIR/profile_enable.json"
else
  curl -fsS --get \\
    --data-urlencode "pid=$SRC_PID" \\
    "$ADMIN_URL/admin/profile/enable" \\
    >"$OUTDIR/profile_enable.json"
fi
EOF
chmod +x "$OUTDIR/pre_trigger_hook.sh"
PRE_TRIGGER_CMD="bash \"$OUTDIR/pre_trigger_hook.sh\""
export PRE_TRIGGER_CMD

cat >"$OUTDIR/trigger_prime_hook.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
python3 - <<'PY' >"$OUTDIR/trigger_times.json"
import json
import time
print(json.dumps({"trigger_start_ns": time.monotonic_ns()}))
PY
TRIGGER_START_NS="\$(python3 - "$OUTDIR/trigger_times.json" <<'PY'
import json
import sys
with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    print(json.load(fh)["trigger_start_ns"])
PY
)"
curl -fsS --get \\
  --data-urlencode "start_ns=\$TRIGGER_START_NS" \\
  "$ADMIN_URL/admin/canary/trigger" \\
  >"$OUTDIR/canary_trigger.json"
EOF
chmod +x "$OUTDIR/trigger_prime_hook.sh"
TRIGGER_PRIME_CMD="bash \"$OUTDIR/trigger_prime_hook.sh\""
export TRIGGER_PRIME_CMD

bash "$SHARE_DIR/run_udp_canary_test.sh" \
  "$OUTDIR" "$SRC_PID" "$DST_PID" "$SRC_IP" "$DST_IP" "$SRC_PORT" "$DST_PORT" "$OLD_IF"

kill "$RIB_POLL_PID" 2>/dev/null || true
wait "$RIB_POLL_PID" 2>/dev/null || true
RIB_POLL_PID=""

curl -fsS "$ADMIN_URL/admin/canary" >"$OUTDIR/admin_canary.json"
curl -fsS --get \
  --data-urlencode "pid=$SRC_PID" \
  ${CANARY_TABLE:+--data-urlencode "table=$CANARY_TABLE"} \
  "$ADMIN_URL/admin/profile/disable" \
  >"$OUTDIR/profile_snapshot.json"

python3 "$SCRIPT_DIR/inspect_canary_measurement.py" \
  --admin-url "$ADMIN_URL" \
  --pin-path "$PIN_PATH" \
  --outdir "$OUTDIR" \
  >"$OUTDIR/summary.stdout.json"

echo "results written to $OUTDIR"
