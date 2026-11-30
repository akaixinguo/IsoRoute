#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  run_fpm_socket_bench.sh [options]

Options:
  --root PATH              Output directory root (default: /tmp/fpm_socket_bench_<ts>)
  --server-bin PATH        FPM sink server binary (default: <repo>/bin/fpm-null-server)
  --client-bin PATH        FPM load client binary (default: <repo>/bin/fpm-sender)
  --listen-host ADDR       Server listen host (default: 127.0.0.1)
  --target-host ADDR       Client target host (default: 127.0.0.1)
  --port N                 TCP port (default: 2620)
  --connections LIST       Comma-separated TCP connection counts (default: 1,4,16,64,256)
  --routes LIST            Comma-separated total FPM frames to send (default: 100000,500000,1000000)
  --batch N                Client frames per send batch (default: 256)
  --hold-ms N              Client keepalive after send (default: 200)
  --server-read-buf BYTES  Server read buffer size (default: 262144)
  --server-rcvbuf BYTES    Server SO_RCVBUF size if > 0 (default: 0)
  --server-settle-ms N     Wait after server ready before client starts (default: 200)
  --post-client-ms N       Wait after client exits before stopping server (default: 500)
  --skip-build             Reuse existing binaries without make
  -h, --help               Show this help

Outputs:
  - runs.csv: per-case raw metrics
  - summary.txt: best client/server throughput summary
  - c<conn>_r<routes>/: server.json, client.json, stderr logs
EOF
  exit 1
}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

ROOT="/tmp/fpm_socket_bench_$(date +%Y%m%d_%H%M%S)"
SERVER_BIN="$REPO_ROOT/bin/fpm-null-server"
CLIENT_BIN="$REPO_ROOT/bin/fpm-sender"
LISTEN_HOST="127.0.0.1"
TARGET_HOST="127.0.0.1"
PORT=2620
CONNECTION_LIST="1,4,16,64,256"
ROUTE_LIST="100000,500000,1000000"
BATCH=256
HOLD_MS=200
SERVER_READ_BUF=262144
SERVER_RCVBUF=0
SERVER_SETTLE_MS=200
POST_CLIENT_MS=500
BUILD_BINS=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --server-bin) SERVER_BIN=$2; shift 2 ;;
    --client-bin) CLIENT_BIN=$2; shift 2 ;;
    --listen-host) LISTEN_HOST=$2; shift 2 ;;
    --target-host) TARGET_HOST=$2; shift 2 ;;
    --port) PORT=$2; shift 2 ;;
    --connections) CONNECTION_LIST=$2; shift 2 ;;
    --routes) ROUTE_LIST=$2; shift 2 ;;
    --batch) BATCH=$2; shift 2 ;;
    --hold-ms) HOLD_MS=$2; shift 2 ;;
    --server-read-buf) SERVER_READ_BUF=$2; shift 2 ;;
    --server-rcvbuf) SERVER_RCVBUF=$2; shift 2 ;;
    --server-settle-ms) SERVER_SETTLE_MS=$2; shift 2 ;;
    --post-client-ms) POST_CLIENT_MS=$2; shift 2 ;;
    --skip-build) BUILD_BINS=0; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown arg: $1" >&2; usage ;;
  esac
done

[[ ${ROOT:0:1} == "/" ]] || { echo "--root must be absolute path" >&2; exit 1; }
[[ ${SERVER_BIN:0:1} == "/" ]] || { echo "--server-bin must be absolute path" >&2; exit 1; }
[[ ${CLIENT_BIN:0:1} == "/" ]] || { echo "--client-bin must be absolute path" >&2; exit 1; }
[[ "$PORT" =~ ^[0-9]+$ ]] || { echo "--port must be integer" >&2; exit 1; }
[[ "$BATCH" =~ ^[0-9]+$ ]] || { echo "--batch must be integer" >&2; exit 1; }
[[ "$HOLD_MS" =~ ^[0-9]+$ ]] || { echo "--hold-ms must be integer" >&2; exit 1; }
[[ "$SERVER_READ_BUF" =~ ^[0-9]+$ ]] || { echo "--server-read-buf must be integer" >&2; exit 1; }
[[ "$SERVER_RCVBUF" =~ ^[0-9]+$ ]] || { echo "--server-rcvbuf must be integer" >&2; exit 1; }
[[ "$SERVER_SETTLE_MS" =~ ^[0-9]+$ ]] || { echo "--server-settle-ms must be integer" >&2; exit 1; }
[[ "$POST_CLIENT_MS" =~ ^[0-9]+$ ]] || { echo "--post-client-ms must be integer" >&2; exit 1; }

mkdir -p "$ROOT"
RUN_CSV="$ROOT/runs.csv"
SUMMARY_TXT="$ROOT/summary.txt"

if (( BUILD_BINS )); then
  make -C "$REPO_ROOT/tools/fpm_null_server" build >/dev/null
  make -C "$REPO_ROOT/tools/fpm_sender" build >/dev/null
fi

[[ -x "$SERVER_BIN" ]] || { echo "server binary not found: $SERVER_BIN" >&2; exit 1; }
[[ -x "$CLIENT_BIN" ]] || { echo "client binary not found: $CLIENT_BIN" >&2; exit 1; }

printf '%s\n' 'connections,routes,client_frames_sent,client_send_window_s,client_send_rps,client_send_bps,server_accepted_connections,server_complete_messages,server_message_window_s,server_message_rps,server_bytes_per_s,delivery_ratio,status' >"$RUN_CSV"

server_pid=""
cleanup() {
  if [[ -n "${server_pid:-}" ]]; then
    kill -INT "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=""
  fi
}
trap cleanup EXIT

wait_for_ready() {
  local path=$1
  local deadline=$((SECONDS + 15))
  while (( SECONDS < deadline )); do
    if [[ -f "$path" ]]; then
      return 0
    fi
    sleep 0.05
  done
  return 1
}

append_row() {
  python3 - "$1" "$2" "$RUN_CSV" <<'PY'
import json
import pathlib
import sys

run_dir = pathlib.Path(sys.argv[1])
connections = sys.argv[2]
run_csv = pathlib.Path(sys.argv[3])
server = json.loads((run_dir / "server.json").read_text())
client = json.loads((run_dir / "client.json").read_text())

frames = int(client.get("frames_sent", 0))
messages = int(server.get("complete_messages", 0))
delivery_ratio = (messages / frames) if frames else 0.0
status = "ok"
if int(client.get("connect_errors", 0)) != 0 or int(client.get("send_errors", 0)) != 0:
    status = "client_error"
elif int(server.get("invalid_headers", 0)) != 0 or int(server.get("read_errors", 0)) != 0:
    status = "server_error"
elif messages != frames:
    status = "count_mismatch"

row = [
    connections,
    str(client.get("routes_requested", 0)),
    str(frames),
    f"{float(client.get('send_window_s', 0.0)):.9f}",
    f"{float(client.get('send_rps', 0.0)):.3f}",
    f"{float(client.get('send_bps', 0.0)):.3f}",
    str(server.get("accepted_connections", 0)),
    str(messages),
    f"{float(server.get('message_window_s', 0.0)):.9f}",
    f"{float(server.get('message_rps', 0.0)):.3f}",
    f"{float(server.get('bytes_per_s', 0.0)):.3f}",
    f"{delivery_ratio:.6f}",
    status,
]
with run_csv.open("a", encoding="utf-8") as fh:
    fh.write(",".join(row) + "\n")
PY
}

IFS=',' read -r -a CONNECTIONS <<<"$CONNECTION_LIST"
IFS=',' read -r -a ROUTES <<<"$ROUTE_LIST"

for connections in "${CONNECTIONS[@]}"; do
  [[ "$connections" =~ ^[0-9]+$ ]] || { echo "invalid connections value: $connections" >&2; exit 1; }
done
for routes in "${ROUTES[@]}"; do
  [[ "$routes" =~ ^[0-9]+$ ]] || { echo "invalid routes value: $routes" >&2; exit 1; }
done

for connections in "${CONNECTIONS[@]}"; do
  for routes in "${ROUTES[@]}"; do
    run_dir="$ROOT/c${connections}_r${routes}"
    mkdir -p "$run_dir"
    ready_file="$run_dir/server.ready"
    rm -f "$ready_file"

    "$SERVER_BIN" \
      --host "$LISTEN_HOST" \
      --port "$PORT" \
      --backlog 8192 \
      --read-buf "$SERVER_READ_BUF" \
      --socket-rcvbuf "$SERVER_RCVBUF" \
      --ready-file "$ready_file" \
      >"$run_dir/server.json" 2>"$run_dir/server.stderr" &
    server_pid=$!

    if ! wait_for_ready "$ready_file"; then
      echo "server did not become ready for c=${connections} r=${routes}" >&2
      exit 1
    fi

    sleep "$(python3 - <<PY
print(${SERVER_SETTLE_MS} / 1000.0)
PY
)"

    "$CLIENT_BIN" \
      --host "$TARGET_HOST" \
      --port "$PORT" \
      --connections "$connections" \
      --routes "$routes" \
      --batch "$BATCH" \
      --hold-ms "$HOLD_MS" \
      >"$run_dir/client.json" 2>"$run_dir/client.stderr"

    sleep "$(python3 - <<PY
print(${POST_CLIENT_MS} / 1000.0)
PY
)"

    kill -INT "$server_pid" 2>/dev/null || true
    wait "$server_pid"
    server_pid=""

    append_row "$run_dir" "$connections"
  done
done

python3 - "$RUN_CSV" "$SUMMARY_TXT" <<'PY'
import csv
import pathlib
import sys

run_csv = pathlib.Path(sys.argv[1])
summary_txt = pathlib.Path(sys.argv[2])
rows = list(csv.DictReader(run_csv.open()))
ok_rows = [r for r in rows if r["status"] == "ok"]
best_client = max(ok_rows, key=lambda r: float(r["client_send_rps"])) if ok_rows else None
best_server = max(ok_rows, key=lambda r: float(r["server_message_rps"])) if ok_rows else None

lines = [f"cases={len(rows)}", f"ok_cases={len(ok_rows)}"]
if best_client is not None:
    lines.append(
        "best_client_send_rps="
        f"{best_client['client_send_rps']} at connections={best_client['connections']} routes={best_client['routes']}"
    )
if best_server is not None:
    lines.append(
        "best_server_message_rps="
        f"{best_server['server_message_rps']} at connections={best_server['connections']} routes={best_server['routes']}"
    )
summary_txt.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(summary_txt.read_text(), end="")
PY
