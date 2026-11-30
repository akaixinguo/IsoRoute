#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 8 ]]; then
  echo "usage: $0 OUTDIR SRC_PID DST_PID SRC_IP DST_IP SRC_PORT DST_PORT OLD_IF" >&2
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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN_PATH="${PIN_PATH:-/sys/fs/bpf/fpm_canary}"
TRACE_PIN_PATH="${TRACE_PIN_PATH:-/sys/fs/bpf/fpm_canary_trace}"
BASE_PIN_PATH="$PIN_PATH"
CANARY_MAGIC="${CANARY_MAGIC:-0x43414e52}"
ROUTE_CHECK_IF="${ROUTE_CHECK_IF:-auto}"
RECOVERY_IF="${RECOVERY_IF:-}"
PPS="${PPS:-2000}"
PAYLOAD_LEN="${PAYLOAD_LEN:-64}"
SEND_SEC="${SEND_SEC:-10}"
POST_SEC="${POST_SEC:-2}"
STABLE_N="${STABLE_N:-5}"
FIXED_WINDOW_PRE_MS="${FIXED_WINDOW_PRE_MS:-200}"
FIXED_WINDOW_POST_MS="${FIXED_WINDOW_POST_MS:-2000}"
FIXED_WINDOW_SEC="${FIXED_WINDOW_SEC:-10}"
TRIGGER_CMD="${TRIGGER_CMD:-}"
RESET_BASELINE_CMD="${RESET_BASELINE_CMD:-}"
ROUTE_READY_TIMEOUT_SEC="${ROUTE_READY_TIMEOUT_SEC:-120}"
ROUTE_READY_POLL_SEC="${ROUTE_READY_POLL_SEC:-0.2}"
BASELINE_SETTLE_SEC="${BASELINE_SETTLE_SEC:-3}"
BASELINE_MIN_OLD_PACKETS="${BASELINE_MIN_OLD_PACKETS:-20}"
BASELINE_MAX_NEW_PACKETS="${BASELINE_MAX_NEW_PACKETS:-0}"
BASELINE_POLL_SEC="${BASELINE_POLL_SEC:-0.1}"
BASELINE_READY_TIMEOUT_SEC="${BASELINE_READY_TIMEOUT_SEC:-}"
PRE_SEND_CMD="${PRE_SEND_CMD:-}"
PRE_TRIGGER_CMD="${PRE_TRIGGER_CMD:-}"
TRIGGER_PRIME_CMD="${TRIGGER_PRIME_CMD:-}"
POST_RUN_CMD="${POST_RUN_CMD:-}"
SETUP_CANARY_BPF_SCRIPT="${SETUP_CANARY_BPF_SCRIPT:-$SCRIPT_DIR/setup_canary_bpf.sh}"
SETUP_TRACE_BPF_SCRIPT="${SETUP_TRACE_BPF_SCRIPT:-$SCRIPT_DIR/setup_canary_trace_bpf.sh}"
UDP_CANARY_SCRIPT="${UDP_CANARY_SCRIPT:-$SCRIPT_DIR/udp_canary.py}"
INSPECT_SCRIPT="${INSPECT_SCRIPT:-$SCRIPT_DIR/inspect_udp_canary_measurement.py}"
TRACE_TARGET_NODES="${TRACE_TARGET_NODES:-}"
TRACE_INSPECT_SCRIPT="${TRACE_INSPECT_SCRIPT:-$SCRIPT_DIR/inspect_canary_path_trace.py}"

if [[ -z "$TRIGGER_CMD" ]]; then
  echo "TRIGGER_CMD is required" >&2
  exit 1
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

# #region debug-point C:udp-canary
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
    "location": "run_udp_canary_test.sh",
    "msg": message,
    "data": json.loads(data_json),
}))
PY
}
# #endregion

mkdir -p "$OUTDIR"
python3 - "$OUTDIR/udp_canary_config.json" "$PPS" "$PAYLOAD_LEN" "$SEND_SEC" "$POST_SEC" "$STABLE_N" "$FIXED_WINDOW_PRE_MS" "$FIXED_WINDOW_POST_MS" "$FIXED_WINDOW_SEC" <<'PY'
import json
import sys
from pathlib import Path

out_path = Path(sys.argv[1])
out_path.write_text(json.dumps({
    "pps": float(sys.argv[2]),
    "payload_len": int(float(sys.argv[3])),
    "send_sec": float(sys.argv[4]),
    "post_sec": float(sys.argv[5]),
    "stable_n": int(float(sys.argv[6])),
    "fixed_window_pre_ms": float(sys.argv[7]),
    "fixed_window_post_ms": float(sys.argv[8]),
    "fixed_window_sec": float(sys.argv[9]),
}, indent=2), encoding="utf-8")
PY

exec_ns() {
  local pid="$1"
  shift
  nsenter -t "$pid" -n "$@"
}

lookup_ifindex() {
  local pid="$1"
  local iface="$2"
  exec_ns "$pid" ip -o link show dev "$iface" | awk -F': ' '{print $1}' | head -n 1
}

list_canary_ifaces() {
  local pid="$1"
  exec_ns "$pid" ip -o link show \
    | awk -F': ' '{print $2}' \
    | cut -d@ -f1 \
    | grep -v '^lo$' \
    || true
}

list_iface_records() {
  local pid="$1"
  exec_ns "$pid" ip -j link show | python3 -c "import json, sys
payload = json.load(sys.stdin)
for item in payload:
    name = item.get('ifname', '')
    if not name or name == 'lo':
        continue
    mac = item.get('address', '')
    print(f\"{item.get('ifindex', 0)}\\t{name}\\t{mac}\")"
}

clear_filter_pref() {
  local pid="$1"
  local iface="$2"
  local pref="$3"
  while exec_ns "$pid" tc filter del dev "$iface" egress pref "$pref" >/dev/null 2>&1; do
    :
  done
}

clear_filter_pref_all_ifaces() {
  local pid="$1"
  local pref="$2"
  while IFS=$'\t' read -r ifindex iface mac; do
    [[ -n "$iface" ]] || continue
    clear_filter_pref "$pid" "$iface" "$pref"
  done < <(list_iface_records "$pid")
}

attach_canary_filters() {
  local pid="$1"
  local old_if="$2"
  local prog_path="$3"
  local pref="${4:-10}"
  while IFS=$'\t' read -r ifindex iface mac; do
    [[ -n "$iface" ]] || continue
    if [[ "$iface" == "eth0" ]]; then
      # eth0 is the container management/mgmt-network interface. It
      # carries FRR control-plane traffic (zebra/OSPF, docker exec
      # channel, etc.) that is unrelated to the canary dataplane flow.
      # Attaching canary there previously let unrelated background
      # traffic feed canary_stats_map's PATH_RECOVERED counter whenever
      # recovery_ifindex==0 (any non-old_if egress counts as recovered),
      # which corrupted wait_for_packet_baseline's readiness check.
      clear_filter_pref "$pid" "$iface" "$pref"
      continue
    fi
    if [[ "$iface" == "dummy0" && "$old_if" != "dummy0" ]]; then
      clear_filter_pref "$pid" "$iface" "$pref"
      continue
    fi
    exec_ns "$pid" tc qdisc add dev "$iface" clsact 2>/dev/null || true
    clear_filter_pref "$pid" "$iface" "$pref"
    exec_ns "$pid" tc filter replace dev "$iface" egress pref "$pref" bpf da object-pinned "$prog_path"
  done < <(list_iface_records "$pid")
}

prepare_trace_targets() {
  local tsv="$OUTDIR/trace_targets.tsv"
  : >"$tsv"
  [[ -n "$TRACE_TARGET_NODES" ]] || return 1
  python3 - "$TRACE_TARGET_NODES" <<'PY' >"$OUTDIR/trace_target_nodes.txt"
import sys

for raw in sys.argv[1].split(","):
    name = raw.strip()
    if name:
        print(name)
PY
  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    local pid
    pid="$(docker inspect -f '{{.State.Pid}}' "$node" 2>/dev/null || true)"
    if [[ -z "$pid" || ! "$pid" =~ ^[0-9]+$ || "$pid" -le 1 ]]; then
      echo "failed to resolve trace target pid: $node" >&2
      return 1
    fi
    while IFS=$'\t' read -r ifindex iface mac; do
      [[ -n "$iface" ]] || continue
      printf '%s\t%s\t%s\t%s\t%s\n' "$node" "$pid" "$ifindex" "$iface" "$mac" >>"$tsv"
    done < <(list_iface_records "$pid")
  done <"$OUTDIR/trace_target_nodes.txt"
  [[ -s "$tsv" ]]
}

write_trace_pin_snapshot() {
  local tag="$1"
  [[ "$TRACE_ENABLED" == "1" ]] || return 0
  {
    echo "# ls"
    ls -la "$TRACE_PIN_PATH" 2>&1 || true
    echo
    echo "# stat"
    stat "$TRACE_PIN_PATH" 2>&1 || true
  } >"$OUTDIR/trace_pin_${tag}.txt"
}

lookup_route_dev() {
  local pid="$1"
  exec_ns "$pid" ip route get "$DST_IP" from "$SRC_IP" 2>/dev/null | awk '{
    for (i = 1; i <= NF; i++) {
      if ($i == "dev" && (i + 1) <= NF) {
        print $(i + 1)
        exit
      }
    }
  }'
}

resolve_route_check_if() {
  if [[ "$ROUTE_CHECK_IF" == "skip" ]]; then
    ROUTE_CHECK_IF_RESOLVED=""
    return 0
  fi
  if [[ -n "${ROUTE_CHECK_IF_RESOLVED:-}" ]]; then
    return 0
  fi
  local expected="$ROUTE_CHECK_IF"
  if [[ -z "$expected" || "$expected" == "auto" ]]; then
    expected="$(lookup_route_dev "$SRC_PID" || true)"
  fi
  if [[ -z "$expected" ]]; then
    echo "failed to resolve baseline route device" >&2
    return 1
  fi
  ROUTE_CHECK_IF_RESOLVED="$expected"
}

read_map_field() {
  local map_path="$1"
  local key="$2"
  local field="$3"
  local payload
  payload="$(bpftool -j map dump pinned "$map_path")"
  python3 - "$key" "$field" "$payload" <<'PY'
import json
import sys

want_key = int(sys.argv[1])
field = sys.argv[2]
payload = json.loads(sys.argv[3])
if isinstance(payload, dict):
    payload = [payload]

def key_to_int(raw):
    if isinstance(raw, int):
        return raw
    if isinstance(raw, list):
        total = 0
        for idx, item in enumerate(raw):
            if isinstance(item, str):
                total |= int(item, 16) << (idx * 8)
            else:
                total |= int(item) << (idx * 8)
        return total
    return None

for entry in payload:
    entry_key = key_to_int(entry.get("key"))
    formatted = entry.get("formatted", {})
    if entry_key != want_key and formatted.get("key") != want_key:
        continue
    if "value" in formatted and isinstance(formatted["value"], dict):
        value = formatted["value"]
    else:
        value = entry.get("value", {})
    print(value.get(field, 0))
    raise SystemExit(0)
print(0)
PY
}

wait_for_route_baseline() {
  resolve_route_check_if
  if [[ -z "${ROUTE_CHECK_IF_RESOLVED:-}" ]]; then
    printf '{"route_dev":"","expected_dev":"","ok":true,"skipped":true}\n' >"$OUTDIR/prefault_route_check.json"
    return 0
  fi
  local deadline_ns
  deadline_ns="$(python3 - "$ROUTE_READY_TIMEOUT_SEC" <<'PY'
import sys
import time
print(time.monotonic_ns() + int(float(sys.argv[1]) * 1_000_000_000))
PY
)"
  while true; do
    local dev
    dev="$(lookup_route_dev "$SRC_PID" || true)"
    if [[ "$dev" == "$ROUTE_CHECK_IF_RESOLVED" ]]; then
      printf '{"route_dev":"%s","expected_dev":"%s","ok":true}\n' "$dev" "$ROUTE_CHECK_IF_RESOLVED" >"$OUTDIR/prefault_route_check.json"
      return 0
    fi
    if python3 - "$deadline_ns" <<'PY'
import sys
import time
raise SystemExit(0 if time.monotonic_ns() > int(sys.argv[1]) else 1)
PY
    then
      printf '{"route_dev":"%s","expected_dev":"%s","ok":false}\n' "${dev:-}" "$ROUTE_CHECK_IF_RESOLVED" >"$OUTDIR/prefault_route_check.json"
      echo "baseline route not restored: expected $ROUTE_CHECK_IF_RESOLVED got ${dev:-<none>}" >&2
      return 1
    fi
    sleep "$ROUTE_READY_POLL_SEC"
  done
}

cleanup_canary_processes() {
  exec_ns "$SRC_PID" sh -c "pkill -f '[u]dp_canary.py' >/dev/null 2>&1 || true"
  if [[ "$DST_PID" != "$SRC_PID" ]]; then
    exec_ns "$DST_PID" sh -c "pkill -f '[u]dp_canary.py' >/dev/null 2>&1 || true"
  fi
}

restore_baseline() {
  if [[ -z "$RESET_BASELINE_CMD" ]]; then
    return 0
  fi
  bash -lc "$RESET_BASELINE_CMD" >"$OUTDIR/prefault_reset.log" 2>&1
}

baseline_settle() {
  python3 - "$BASELINE_SETTLE_SEC" >"$OUTDIR/prefault_settle.json" <<'PY'
import json
import sys
import time

settle = float(sys.argv[1])
if settle > 0:
    time.sleep(settle)

print(json.dumps({
    "settle_sec": settle,
    "applied": settle > 0,
}, indent=2))
PY
}

wait_for_packet_baseline() {
  # Baseline readiness is judged from the receiver's own packet log, not
  # from tc-side canary_stats_map. In a mesh topology, canary_switch is
  # attached to every non-old_if egress on the source router (each
  # physical direction), and with recovery_ifindex==0 any such egress
  # counts as PATH_RECOVERED. The same UDP flow can be observed on more
  # than one of those egress points, so canary_stats_map's PATH_RECOVERED
  # counter is not a reliable "no recovered traffic yet" signal here.
  # Receiver-side sequence continuity is what the primary blackhole
  # metric already relies on, so gating baseline on it keeps the whole
  # measurement self-consistent.
  local deadline_ns
  deadline_ns="$(python3 - "$BASELINE_READY_TIMEOUT_SEC" "$BASELINE_MIN_OLD_PACKETS" "$PPS" <<'PY'
import sys
import time

explicit = sys.argv[1].strip()
min_old_packets = max(int(sys.argv[2]), 1)
pps = max(float(sys.argv[3]), 1.0)

if explicit:
    timeout_sec = float(explicit)
else:
    timeout_sec = max(2.0, min_old_packets / pps + 1.0)

print(time.monotonic_ns() + int(timeout_sec * 1_000_000_000))
PY
)"
  local receiver_csv="$OUTDIR/receiver.csv"
  while true; do
    local old_packets recovered_packets
    old_packets="0"
    recovered_packets="0"
    if [[ -s "$receiver_csv" ]]; then
      read -r old_packets recovered_packets <<<"$(python3 - "$receiver_csv" <<'PY'
import csv
import sys

path = sys.argv[1]
rows = []
with open(path, newline="", encoding="utf-8") as fh:
    for row in csv.DictReader(fh):
        try:
            rows.append(int(row["seq"]))
        except (KeyError, TypeError, ValueError):
            # Tolerate a partial last line from a concurrently-written file.
            continue

if not rows:
    print(0, 0)
    raise SystemExit(0)

missing = 0
prev = None
for seq in rows:
    if prev is not None and seq != prev + 1:
        missing += seq - prev - 1
    prev = seq

print(len(rows), missing)
PY
)"
    fi
    if (( old_packets >= BASELINE_MIN_OLD_PACKETS && recovered_packets <= BASELINE_MAX_NEW_PACKETS )); then
      python3 - "$old_packets" "$recovered_packets" "$BASELINE_MIN_OLD_PACKETS" "$BASELINE_MAX_NEW_PACKETS" >"$OUTDIR/prefault_packet_check.json" <<'PY'
import json
import sys
print(json.dumps({
    "old_packets": int(sys.argv[1]),
    "recovered_packets": int(sys.argv[2]),
    "min_old_packets": int(sys.argv[3]),
    "max_recovered_packets": int(sys.argv[4]),
    "ok": True,
}, indent=2))
PY
      return 0
    fi
    if python3 - "$deadline_ns" <<'PY'
import sys
import time
raise SystemExit(0 if time.monotonic_ns() > int(sys.argv[1]) else 1)
PY
    then
      python3 - "$old_packets" "$recovered_packets" "$BASELINE_MIN_OLD_PACKETS" "$BASELINE_MAX_NEW_PACKETS" >"$OUTDIR/prefault_packet_check.json" <<'PY'
import json
import sys
print(json.dumps({
    "old_packets": int(sys.argv[1]),
    "recovered_packets": int(sys.argv[2]),
    "min_old_packets": int(sys.argv[3]),
    "max_recovered_packets": int(sys.argv[4]),
    "ok": False,
}, indent=2))
PY
      echo "baseline packet check failed: old_packets=$old_packets recovered_packets=$recovered_packets" >&2
      return 1
    fi
    sleep "$BASELINE_POLL_SEC"
  done
}

pack_canary_value_hex() {
  python3 - "$SRC_IP" "$DST_IP" "$SRC_PORT" "$DST_PORT" "$OLD_IFINDEX" "$RECOVERY_IFINDEX" "$STABLE_N" "$CANARY_MAGIC" "$STATS_ENABLED" "$TRACE_ENABLED" <<'PY'
import socket
import struct
import sys

src_ip, dst_ip, src_port, dst_port, old_ifindex, recovery_ifindex, stable_n, magic, stats_enabled, trace_enabled = sys.argv[1:]
src_u32 = struct.unpack("<I", socket.inet_aton(src_ip))[0]
dst_u32 = struct.unpack("<I", socket.inet_aton(dst_ip))[0]
payload = struct.pack(
    "<IIIIHHIIIIII",
    1,
    2,
    src_u32,
    dst_u32,
    int(src_port),
    int(dst_port),
    int(old_ifindex),
    int(recovery_ifindex),
    int(stable_n),
    int(magic, 0),
    int(stats_enabled),
    int(trace_enabled),
)
print(" ".join(f"{b:02x}" for b in payload))
PY
}

pack_trace_value_hex() {
  python3 - "$CANARY_MAGIC" <<'PY'
import struct
import sys

magic = sys.argv[1]
payload = struct.pack(
    "<III",
    1,
    2,
    int(magic, 0),
)
print(" ".join(f"{b:02x}" for b in payload))
PY
}

pack_trace_key_hex() {
  python3 - "$SRC_IP" "$DST_IP" "$SRC_PORT" "$DST_PORT" <<'PY'
import socket
import struct
import sys

src_ip, dst_ip, src_port, dst_port = sys.argv[1:]
payload = struct.pack(
    "<IIHH",
    struct.unpack("<I", socket.inet_aton(src_ip))[0],
    struct.unpack("<I", socket.inet_aton(dst_ip))[0],
    int(src_port),
    int(dst_port),
)
print(" ".join(f"{b:02x}" for b in payload))
PY
}

OLD_IFINDEX="$(lookup_ifindex "$SRC_PID" "$OLD_IF")"
if [[ -z "$OLD_IFINDEX" ]]; then
  echo "failed to resolve ifindex for $OLD_IF" >&2
  exit 1
fi
RECOVERY_IFINDEX=0
STATS_ENABLED=1
TRACE_ENABLED=0
if [[ -n "$RECOVERY_IF" ]]; then
  RECOVERY_IFINDEX="$(lookup_ifindex "$SRC_PID" "$RECOVERY_IF")"
  if [[ -z "$RECOVERY_IFINDEX" ]]; then
    echo "failed to resolve recovery ifindex for $RECOVERY_IF" >&2
    exit 1
  fi
fi
mapfile -t CANARY_IFACES < <(list_canary_ifaces "$SRC_PID")

if (( ${#CANARY_IFACES[@]} == 0 )); then
  echo "no candidate canary interfaces found in source netns" >&2
  exit 1
fi

cleanup() {
  set +e
  if [[ -n "${SENDER_PID:-}" ]]; then
    kill "$SENDER_PID" 2>/dev/null || true
  fi
  if [[ -n "${RECEIVER_PID:-}" ]]; then
    kill "$RECEIVER_PID" 2>/dev/null || true
  fi
  cleanup_canary_processes
}
trap cleanup EXIT

restore_baseline
wait_for_route_baseline
baseline_settle

bash "$SETUP_CANARY_BPF_SCRIPT" >"$OUTDIR/setup_canary_bpf.log" 2>&1

bpftool map update pinned "$BASE_PIN_PATH/canary_config_map" \
  key hex 00 00 00 00 \
  value hex $(pack_canary_value_hex)

# Explicitly zero canary_stats_map/canary_runtime_map after (re)pinning.
# A live tc filter from a previous run keeps its old prog+maps alive in
# the kernel until attach_canary_filters below replaces the filter, so a
# freshly re-pinned map path is not on its own a guarantee that the stats
# this run observes start at zero. Zeroing here makes wait_for_packet_baseline
# immune to any such leftover/residual counts.
zero_canary_stats() {
  local path="$1"
  local zero_stats_value_hex="00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00"
  local zero_runtime_value_hex="00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00"
  bpftool map update pinned "$path/canary_stats_map" key hex 00 00 00 00 value hex $zero_stats_value_hex 2>/dev/null || true
  bpftool map update pinned "$path/canary_stats_map" key hex 01 00 00 00 value hex $zero_stats_value_hex 2>/dev/null || true
  bpftool map update pinned "$path/canary_runtime_map" key hex 00 00 00 00 value hex $zero_runtime_value_hex 2>/dev/null || true
}
zero_canary_stats "$BASE_PIN_PATH"

attach_canary_filters "$SRC_PID" "$OLD_IF" "$BASE_PIN_PATH/prog" 10

if prepare_trace_targets; then
  TRACE_ENABLED=1
  PIN_PATH="$TRACE_PIN_PATH" bash "$SETUP_TRACE_BPF_SCRIPT" >"$OUTDIR/setup_canary_trace_bpf.log" 2>&1
  bpftool map update pinned "$TRACE_PIN_PATH/canary_trace_config_map" \
    key hex $(pack_trace_key_hex) \
    value hex $(pack_trace_value_hex)
  write_trace_pin_snapshot "after_setup"
  # Clear any residual trace filters on the source before skipping SRC_PID below.
  clear_filter_pref_all_ifaces "$SRC_PID" 20
  awk -F'\t' '!seen[$2]++ { print $2 }' "$OUTDIR/trace_targets.tsv" | while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    if [[ "$pid" == "$SRC_PID" ]]; then
      continue
    fi
    attach_canary_filters "$pid" "$OLD_IF" "$TRACE_PIN_PATH/prog" 20
  done
  bash "$SETUP_CANARY_BPF_SCRIPT" >"$OUTDIR/setup_canary_bpf.log" 2>&1
  bpftool map update pinned "$BASE_PIN_PATH/canary_config_map" \
    key hex 00 00 00 00 \
    value hex $(pack_canary_value_hex)
  attach_canary_filters "$SRC_PID" "$OLD_IF" "$BASE_PIN_PATH/prog" 10
  write_trace_pin_snapshot "after_base_resetup"
fi

if [[ -n "$PRE_SEND_CMD" ]]; then
  bash -lc "$PRE_SEND_CMD" >"$OUTDIR/pre_send_hook.log" 2>&1
fi

write_trace_pin_snapshot "before_send"

cleanup_canary_processes
exec_ns "$DST_PID" python3 "$UDP_CANARY_SCRIPT" recv \
  --bind-ip "$DST_IP" \
  --dest-port "$DST_PORT" \
  --log-file "$OUTDIR/receiver.csv" \
  --magic "$CANARY_MAGIC" \
  >"$OUTDIR/receiver.log" 2>&1 &
RECEIVER_PID="$!"

exec_ns "$SRC_PID" python3 "$UDP_CANARY_SCRIPT" send \
  --bind-ip "$SRC_IP" \
  --dest-ip "$DST_IP" \
  --src-port "$SRC_PORT" \
  --dest-port "$DST_PORT" \
  --pps "$PPS" \
  --duration-sec "$SEND_SEC" \
  --payload-len "$PAYLOAD_LEN" \
  --magic "$CANARY_MAGIC" \
  >"$OUTDIR/sender.log" 2>&1 &
SENDER_PID="$!"

wait_for_packet_baseline
write_trace_pin_snapshot "after_packet_baseline"

report_debug_event "C" "[DEBUG] packet baseline ready" "$(python3 - "$OUTDIR/prefault_packet_check.json" <<'PY'
import json
import sys
with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    payload = json.load(fh)
print(json.dumps(payload))
PY
)"

if [[ -n "$PRE_TRIGGER_CMD" ]]; then
  bash -lc "$PRE_TRIGGER_CMD" >"$OUTDIR/pre_trigger_hook.log" 2>&1
fi

TRIGGER_START_NS=""
export TRIGGER_START_NS OUTDIR SRC_PID DST_PID SRC_IP DST_IP SRC_PORT DST_PORT OLD_IF RECOVERY_IF
export PIN_PATH="$BASE_PIN_PATH"

bash -lc "$TRIGGER_CMD" >"$OUTDIR/trigger.log" 2>&1

if [[ ! -f "$OUTDIR/trigger_times.json" ]]; then
  echo "trigger_times.json not written by trigger command" >&2
  exit 1
fi

TRIGGER_START_NS="$(python3 - "$OUTDIR/trigger_times.json" <<'PY'
import json
import sys
with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    print(json.load(fh)["trigger_start_ns"])
PY
)"
export TRIGGER_START_NS
report_debug_event "D" "[DEBUG] trigger armed" "$(python3 - "$TRIGGER_START_NS" "$SRC_IP" "$DST_IP" "$OLD_IF" "$RECOVERY_IF" <<'PY'
import json
import sys
print(json.dumps({
    "trigger_start_ns": int(sys.argv[1]),
    "src_ip": sys.argv[2],
    "dst_ip": sys.argv[3],
    "old_if": sys.argv[4],
    "recovery_if": sys.argv[5],
}))
PY
)"

python3 - <<'PY' >"$OUTDIR/trigger_end.json"
import json
import time
print(json.dumps({"trigger_end_ns": time.monotonic_ns()}))
PY

report_debug_event "D" "[DEBUG] trigger completed" "$(python3 - "$OUTDIR/trigger_end.json" <<'PY'
import json
import sys
with open(sys.argv[1], 'r', encoding='utf-8') as fh:
    payload = json.load(fh)
print(json.dumps(payload))
PY
)"

wait "$SENDER_PID"
sleep "$POST_SEC"
kill "$RECEIVER_PID" 2>/dev/null || true
wait "$RECEIVER_PID" 2>/dev/null || true
RECEIVER_PID=""

if [[ -n "$POST_RUN_CMD" ]]; then
  bash -lc "$POST_RUN_CMD" >"$OUTDIR/post_run_hook.log" 2>&1
fi

bpftool -j map dump pinned "$BASE_PIN_PATH/canary_stats_map" >"$OUTDIR/canary_stats_map.json"
bpftool -j map dump pinned "$BASE_PIN_PATH/canary_runtime_map" >"$OUTDIR/canary_runtime_map.json"
if [[ "$TRACE_ENABLED" == "1" ]]; then
  write_trace_pin_snapshot "before_dump"
  bpftool -j map dump pinned "$TRACE_PIN_PATH/canary_trace_map" >"$OUTDIR/canary_trace_map.json"
fi

python3 "$INSPECT_SCRIPT" \
  --pin-path "$BASE_PIN_PATH" \
  --outdir "$OUTDIR" \
  >"$OUTDIR/summary.stdout.json"

if [[ "$TRACE_ENABLED" == "1" ]]; then
  python3 "$TRACE_INSPECT_SCRIPT" --outdir "$OUTDIR" >"$OUTDIR/path_trace.stdout.json"
fi

echo "results written to $OUTDIR"
