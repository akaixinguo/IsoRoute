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
TRACE_PIN_PATH="${TRACE_PIN_PATH:-/sys/fs/bpf/fpm_canary_trace}"
TRACE_TARGET_NODES="${TRACE_TARGET_NODES:-}"
TRIGGER_CMD="${TRIGGER_CMD:-}"
RESET_BASELINE_CMD="${RESET_BASELINE_CMD:-}"
PPS="${PPS:-1000}"
PAYLOAD_LEN="${PAYLOAD_LEN:-64}"
SEND_SEC="${SEND_SEC:-10}"
POST_SEC="${POST_SEC:-2}"
PREFAULT_SEC="${PREFAULT_SEC:-2}"
CANARY_MAGIC="${CANARY_MAGIC:-0x43414e52}"
ROUTE_READY_TIMEOUT_SEC="${ROUTE_READY_TIMEOUT_SEC:-120}"
ROUTE_READY_POLL_SEC="${ROUTE_READY_POLL_SEC:-0.2}"
SETUP_TRACE_BPF_SCRIPT="${SETUP_TRACE_BPF_SCRIPT:-$SCRIPT_DIR/setup_canary_trace_bpf.sh}"
UDP_CANARY_SCRIPT="${UDP_CANARY_SCRIPT:-$SCRIPT_DIR/udp_canary.py}"
TRACE_INSPECT_SCRIPT="${TRACE_INSPECT_SCRIPT:-$SCRIPT_DIR/inspect_canary_path_trace.py}"

if [[ -z "$TRIGGER_CMD" ]]; then
  echo "TRIGGER_CMD is required" >&2
  exit 1
fi
if [[ -z "$TRACE_TARGET_NODES" ]]; then
  echo "TRACE_TARGET_NODES is required" >&2
  exit 1
fi
if [[ "${EUID}" -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

mkdir -p "$OUTDIR"

exec_ns() {
  local pid="$1"
  shift
  nsenter -t "$pid" -n "$@"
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

cleanup_trace_filters() {
  [[ -f "$OUTDIR/trace_targets.tsv" ]] || return 0
  awk -F'\t' '!seen[$2]++ { print $2 }' "$OUTDIR/trace_targets.tsv" | while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    clear_filter_pref_all_ifaces "$pid" 20
  done
}

attach_trace_filters() {
  local pid="$1"
  local prog_path="$2"
  local pref="${3:-20}"
  while IFS=$'\t' read -r ifindex iface mac; do
    [[ -n "$iface" ]] || continue
    if [[ "$iface" == "dummy0" && "$OLD_IF" != "dummy0" ]]; then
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

wait_for_route_baseline() {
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
    if [[ "$dev" == "$OLD_IF" ]]; then
      printf '{"route_dev":"%s","expected_dev":"%s","ok":true}\n' "$dev" "$OLD_IF" >"$OUTDIR/prefault_route_check.json"
      return 0
    fi
    if python3 - "$deadline_ns" <<'PY'
import sys
import time
raise SystemExit(0 if time.monotonic_ns() > int(sys.argv[1]) else 1)
PY
    then
      printf '{"route_dev":"%s","expected_dev":"%s","ok":false}\n' "${dev:-}" "$OLD_IF" >"$OUTDIR/prefault_route_check.json"
      echo "baseline route not restored: expected $OLD_IF got ${dev:-<none>}" >&2
      return 1
    fi
    sleep "$ROUTE_READY_POLL_SEC"
  done
}

restore_baseline() {
  if [[ -n "$RESET_BASELINE_CMD" ]]; then
    bash -lc "$RESET_BASELINE_CMD" >"$OUTDIR/prefault_reset.log" 2>&1
  fi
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

cleanup_canary_processes() {
  exec_ns "$SRC_PID" sh -c "pkill -f '[u]dp_canary.py' >/dev/null 2>&1 || true"
  if [[ "$DST_PID" != "$SRC_PID" ]]; then
    exec_ns "$DST_PID" sh -c "pkill -f '[u]dp_canary.py' >/dev/null 2>&1 || true"
  fi
}

cleanup() {
  set +e
  if [[ -n "${SENDER_PID:-}" ]]; then
    kill "$SENDER_PID" 2>/dev/null || true
  fi
  if [[ -n "${RECEIVER_PID:-}" ]]; then
    kill "$RECEIVER_PID" 2>/dev/null || true
  fi
  cleanup_canary_processes
  cleanup_trace_filters
}
trap cleanup EXIT

restore_baseline
wait_for_route_baseline
prepare_trace_targets
python3 - "$OUTDIR/flowset.csv" "$SRC_IP" "$DST_IP" "$SRC_PORT" "$DST_PORT" "$OLD_IF" <<'PY'
import csv
import sys

path, src_ip, dst_ip, src_port, dst_port, old_if = sys.argv[1:]
with open(path, "w", newline="", encoding="utf-8") as fh:
    writer = csv.DictWriter(
        fh,
        fieldnames=["flow_id", "src_ip", "dst_ip", "src_port", "dst_port", "old_if"],
    )
    writer.writeheader()
    writer.writerow(
        {
            "flow_id": "single_flow",
            "src_ip": src_ip,
            "dst_ip": dst_ip,
            "src_port": src_port,
            "dst_port": dst_port,
            "old_if": old_if,
        }
    )
PY
PIN_PATH="$TRACE_PIN_PATH" bash "$SETUP_TRACE_BPF_SCRIPT" >"$OUTDIR/setup_canary_trace_bpf.log" 2>&1
bpftool map update pinned "$TRACE_PIN_PATH/canary_trace_config_map" \
  key hex $(pack_trace_key_hex) \
  value hex $(pack_trace_value_hex)

awk -F'\t' '!seen[$2]++ { print $2 }' "$OUTDIR/trace_targets.tsv" | while IFS= read -r pid; do
  [[ -n "$pid" ]] || continue
  attach_trace_filters "$pid" "$TRACE_PIN_PATH/prog" 20
done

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

sleep "$PREFAULT_SEC"

python3 - <<'PY' >"$OUTDIR/trigger_times.json"
import json
import time
print(json.dumps({"trigger_start_ns": time.monotonic_ns()}))
PY

bash -lc "$TRIGGER_CMD" >"$OUTDIR/trigger.log" 2>&1

python3 - <<'PY' >"$OUTDIR/trigger_end.json"
import json
import time
print(json.dumps({"trigger_end_ns": time.monotonic_ns()}))
PY

wait "$SENDER_PID"
sleep "$POST_SEC"
kill "$RECEIVER_PID" 2>/dev/null || true
wait "$RECEIVER_PID" 2>/dev/null || true
RECEIVER_PID=""

bpftool -j map dump pinned "$TRACE_PIN_PATH/canary_trace_map" >"$OUTDIR/canary_trace_map.json"
python3 "$TRACE_INSPECT_SCRIPT" --outdir "$OUTDIR" >"$OUTDIR/path_trace.stdout.json"

echo "results written to $OUTDIR"
