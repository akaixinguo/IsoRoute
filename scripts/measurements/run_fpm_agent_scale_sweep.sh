#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  run_fpm_agent_scale_sweep.sh [options]

Options:
  --root PATH              Output directory root (default: /tmp/fpm_agent_scale_sweep_<ts>)
  --sizes LIST             Comma-separated sizes (default: 100,200,400,500,800,1000,1200,1400,1584,1600)
  --repeats N              Repeats per size (default: 10)
  --targets N              Active containers per run (default: 100)
  --count N                Routes per active container (default: 10000)
  --jobs N                 Parallel vtysh workers (default: 16)
  --start-ip A.B.C.D       First route prefix (default: 20.0.0.0)
  --nexthop A.B.C.D|auto   Nexthop or "auto" for per-container gateway (default: auto)
  --pick MODE              Target selection mode: first|random (default: first)
  --seed N                 Random seed when --pick random
  --table N                Optional zebra table id
  --instance N             Optional zapi instance id
  --image NAME             FRR docker image (default: frr-ospf-nflood-nage-nkrnl:sharpd)
  --agent-bin PATH         fpm-agent binary path (default: <repo>/bin/fpm-agent)
  --agent-gomaxprocs N     Set FPM_AGENT_GOMAXPROCS when starting agent
  --agent-worker-affinity LIST  Set FPM_AGENT_WORKER_AFFINITY, e.g. 0-7 or auto
  --agent-executor-affinity LIST  Set FPM_AGENT_EXECUTOR_AFFINITY
  --agent-taskset LIST     Run agent under taskset -c LIST
  --install-window-idle-ms N  Agent install_window idle threshold in ms (default: 1000)
  --skip-build-agent       Reuse existing agent binary without go build
  --skip-setup-bpf         Skip scripts/setup-bpf.sh
  --reuse-agent            Reuse an already running agent on 127.0.0.1:2621
  --readiness-jobs N       Parallel readiness checks (default: 32)
  --repair-attempts N      Max readiness repair attempts (default: 3)
  --readiness-stabilize-retries N  Retries after repair/final check (default: 5)
  --readiness-stabilize-sleep N    Seconds between stabilize retries (default: 2)
  --name-regex REGEX       Container regex for readiness count (default: ^S[0-9]+_[0-9]+$)
  --fpm-enable-parallel N  Parallelism for enable_frr_FPM.sh (default: 16)
  --fpm-settle-sec N       Sleep after enabling FPM (default: 3)
  --agent-ready-timeout N  Seconds to wait for agent admin/maps (default: 60)
  --route-sync-timeout N   Seconds to wait for agent route count to converge (default: 300)
  --admin-http-timeout N   Seconds for each agent admin HTTP request (default: 30)
  --ebpf-probe             Enable bpftrace syscall window probe for fpm-agent (default)
  --no-ebpf-probe          Disable eBPF syscall probe, use wall time only
  --ebpf-target TARGET     Probe target comm/pid list or "auto" (default: auto)
  --ebpf-ready-timeout N   Seconds to wait for eBPF probe READY (default: 60)
  --ebpf-idle-ms N         Idle ms before eBPF probe auto-exits (default: 5000)
  --ebpf-max-sec N         Max seconds for eBPF probe (default: 300)
  --start-clean            Run delNet.sh once before the sweep when incremental mode is used
  --clean-between-sizes    Run delNet.sh before each size (default)
  --incremental-between-sizes  Reuse previous live topology instead of cleaning
  --reuse-live-topology    Skip build when live container count already matches requested size
  --require-exact-container-count  Fail if live container count != requested size (default)
  --allow-inexact-container-count  Keep running even if live container count differs
  -h, --help               Show this help

Outputs:
  - runs.csv: per-run throughput and validation result
  - stats.csv: aggregate metrics per size
  - progress.log: build and run progress
  - fpm-agent.log: agent stdout/stderr when this script starts the agent
  - s<size>/run<k>/*: raw install/remove/readiness/agent artifacts
EOF
  exit 1
}

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

BUILD_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/build_constellation_parallel_netonly.sh"
READY_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/check_frr_readiness.sh"
REPAIR_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/stop_frr.sh"
INJECT_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/sharp_inject_routes.sh"
DELNET_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/delNet.sh"
ENABLE_FPM_SCRIPT="$REPO_ROOT/scripts/Network_sharpd/enable_frr_FPM.sh"
SETUP_BPF_SCRIPT="$REPO_ROOT/scripts/setup-bpf.sh"
EBPF_WINDOW_TMPL="$SCRIPT_DIR/baseline_ebpf_window.bt.tmpl"

ROOT="/tmp/fpm_agent_scale_sweep_$(date +%Y%m%d_%H%M%S)"
SIZE_LIST="100,200,400,500,800,1000,1200,1400,1584,1600"
REPEATS=10
ACTIVE_TARGETS=100
ROUTES_PER_TARGET=10000
INJECT_JOBS=16
START_IP="20.0.0.0"
NEXTHOP="auto"
PICK_MODE="first"
SEED=""
TABLE=""
INSTANCE=""
IMAGE="frr-ospf-nflood-nage-nkrnl:sharpd"
AGENT_BIN="$REPO_ROOT/bin/fpm-agent"
AGENT_GOMAXPROCS=""
AGENT_WORKER_AFFINITY=""
AGENT_EXECUTOR_AFFINITY=""
AGENT_TASKSET=""
INSTALL_WINDOW_IDLE_MS=1000
BUILD_AGENT=1
SETUP_BPF=1
REUSE_AGENT=0
READINESS_JOBS=32
REPAIR_ATTEMPTS=3
READINESS_STABILIZE_RETRIES=5
READINESS_STABILIZE_SLEEP=2
NAME_REGEX='^S[0-9]+_[0-9]+$'
FPM_ENABLE_PARALLEL=16
FPM_SETTLE_SEC=3
AGENT_READY_TIMEOUT=60
ROUTE_SYNC_TIMEOUT=300
ADMIN_HTTP_TIMEOUT=30
EBPF_PROBE_ENABLED=1
EBPF_TARGET="auto"
EBPF_READY_TIMEOUT=60
EBPF_IDLE_MS=5000
EBPF_MAX_SEC=300
START_CLEAN=0
CLEAN_BETWEEN_SIZES=1
REUSE_LIVE_TOPOLOGY=0
REQUIRE_EXACT_CONTAINER_COUNT=1
ADMIN_BASE_URL="http://127.0.0.1:2621"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --sizes) SIZE_LIST=$2; shift 2 ;;
    --repeats) REPEATS=$2; shift 2 ;;
    --targets) ACTIVE_TARGETS=$2; shift 2 ;;
    --count) ROUTES_PER_TARGET=$2; shift 2 ;;
    --jobs) INJECT_JOBS=$2; shift 2 ;;
    --start-ip) START_IP=$2; shift 2 ;;
    --nexthop) NEXTHOP=$2; shift 2 ;;
    --pick) PICK_MODE=$2; shift 2 ;;
    --seed) SEED=$2; shift 2 ;;
    --table) TABLE=$2; shift 2 ;;
    --instance) INSTANCE=$2; shift 2 ;;
    --image) IMAGE=$2; shift 2 ;;
    --agent-bin) AGENT_BIN=$2; shift 2 ;;
    --agent-gomaxprocs) AGENT_GOMAXPROCS=$2; shift 2 ;;
    --agent-worker-affinity) AGENT_WORKER_AFFINITY=$2; shift 2 ;;
    --agent-executor-affinity) AGENT_EXECUTOR_AFFINITY=$2; shift 2 ;;
    --agent-taskset) AGENT_TASKSET=$2; shift 2 ;;
    --install-window-idle-ms) INSTALL_WINDOW_IDLE_MS=$2; shift 2 ;;
    --skip-build-agent) BUILD_AGENT=0; shift ;;
    --skip-setup-bpf) SETUP_BPF=0; shift ;;
    --reuse-agent) REUSE_AGENT=1; shift ;;
    --readiness-jobs) READINESS_JOBS=$2; shift 2 ;;
    --repair-attempts) REPAIR_ATTEMPTS=$2; shift 2 ;;
    --readiness-stabilize-retries) READINESS_STABILIZE_RETRIES=$2; shift 2 ;;
    --readiness-stabilize-sleep) READINESS_STABILIZE_SLEEP=$2; shift 2 ;;
    --name-regex) NAME_REGEX=$2; shift 2 ;;
    --fpm-enable-parallel) FPM_ENABLE_PARALLEL=$2; shift 2 ;;
    --fpm-settle-sec) FPM_SETTLE_SEC=$2; shift 2 ;;
    --agent-ready-timeout) AGENT_READY_TIMEOUT=$2; shift 2 ;;
    --route-sync-timeout) ROUTE_SYNC_TIMEOUT=$2; shift 2 ;;
    --admin-http-timeout) ADMIN_HTTP_TIMEOUT=$2; shift 2 ;;
    --ebpf-probe) EBPF_PROBE_ENABLED=1; shift ;;
    --no-ebpf-probe) EBPF_PROBE_ENABLED=0; shift ;;
    --ebpf-target) EBPF_TARGET=$2; shift 2 ;;
    --ebpf-ready-timeout) EBPF_READY_TIMEOUT=$2; shift 2 ;;
    --ebpf-idle-ms) EBPF_IDLE_MS=$2; shift 2 ;;
    --ebpf-max-sec) EBPF_MAX_SEC=$2; shift 2 ;;
    --start-clean) START_CLEAN=1; shift ;;
    --clean-between-sizes) CLEAN_BETWEEN_SIZES=1; shift ;;
    --incremental-between-sizes) CLEAN_BETWEEN_SIZES=0; shift ;;
    --reuse-live-topology) REUSE_LIVE_TOPOLOGY=1; shift ;;
    --require-exact-container-count) REQUIRE_EXACT_CONTAINER_COUNT=1; shift ;;
    --allow-inexact-container-count) REQUIRE_EXACT_CONTAINER_COUNT=0; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown arg: $1" >&2; usage ;;
  esac
done

[[ $(id -u) -eq 0 ]] || { echo "Please run as root (sudo)." >&2; exit 1; }
[[ ${ROOT:0:1} == "/" ]] || { echo "--root must be absolute path" >&2; exit 1; }
[[ ${AGENT_BIN:0:1} == "/" ]] || { echo "--agent-bin must be absolute path" >&2; exit 1; }
[[ "$REPEATS" =~ ^[0-9]+$ ]] || { echo "--repeats must be integer" >&2; exit 1; }
[[ "$ACTIVE_TARGETS" =~ ^[0-9]+$ ]] || { echo "--targets must be integer" >&2; exit 1; }
[[ "$ROUTES_PER_TARGET" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ -z "$AGENT_GOMAXPROCS" || "$AGENT_GOMAXPROCS" =~ ^[0-9]+$ ]] || { echo "--agent-gomaxprocs must be integer" >&2; exit 1; }
[[ -z "$INSTALL_WINDOW_IDLE_MS" || "$INSTALL_WINDOW_IDLE_MS" =~ ^[0-9]+$ ]] || { echo "--install-window-idle-ms must be integer" >&2; exit 1; }
[[ "$INJECT_JOBS" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ "$READINESS_JOBS" =~ ^[0-9]+$ ]] || { echo "--readiness-jobs must be integer" >&2; exit 1; }
[[ "$REPAIR_ATTEMPTS" =~ ^[0-9]+$ ]] || { echo "--repair-attempts must be integer" >&2; exit 1; }
[[ "$READINESS_STABILIZE_RETRIES" =~ ^[0-9]+$ ]] || { echo "--readiness-stabilize-retries must be integer" >&2; exit 1; }
[[ "$READINESS_STABILIZE_SLEEP" =~ ^[0-9]+$ ]] || { echo "--readiness-stabilize-sleep must be integer" >&2; exit 1; }
[[ "$FPM_ENABLE_PARALLEL" =~ ^[0-9]+$ ]] || { echo "--fpm-enable-parallel must be integer" >&2; exit 1; }
[[ "$FPM_SETTLE_SEC" =~ ^[0-9]+$ ]] || { echo "--fpm-settle-sec must be integer" >&2; exit 1; }
[[ "$AGENT_READY_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "--agent-ready-timeout must be integer" >&2; exit 1; }
[[ "$ROUTE_SYNC_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "--route-sync-timeout must be integer" >&2; exit 1; }
[[ "$ADMIN_HTTP_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "--admin-http-timeout must be integer" >&2; exit 1; }
[[ "$EBPF_READY_TIMEOUT" =~ ^[0-9]+$ ]] || { echo "--ebpf-ready-timeout must be integer" >&2; exit 1; }
[[ "$EBPF_IDLE_MS" =~ ^[0-9]+$ ]] || { echo "--ebpf-idle-ms must be integer" >&2; exit 1; }
[[ "$EBPF_MAX_SEC" =~ ^[0-9]+$ ]] || { echo "--ebpf-max-sec must be integer" >&2; exit 1; }
case "$PICK_MODE" in
  first|random) ;;
  *) echo "--pick must be first|random" >&2; exit 1 ;;
esac
if [[ -n "$SEED" && ! "$SEED" =~ ^[0-9]+$ ]]; then
  echo "--seed must be integer" >&2
  exit 1
fi
if [[ -n "$SEED" && "$PICK_MODE" != "random" ]]; then
  echo "--seed requires --pick random" >&2
  exit 1
fi
[[ -z "$TABLE" || "$TABLE" =~ ^[0-9]+$ ]] || { echo "--table must be integer" >&2; exit 1; }
[[ -z "$INSTANCE" || "$INSTANCE" =~ ^[0-9]+$ ]] || { echo "--instance must be integer" >&2; exit 1; }
if (( EBPF_PROBE_ENABLED )); then
  command -v bpftrace >/dev/null 2>&1 || { echo "bpftrace not found; required for --ebpf-probe" >&2; exit 1; }
  [[ -f "$EBPF_WINDOW_TMPL" ]] || { echo "ebpf window template not found: $EBPF_WINDOW_TMPL" >&2; exit 1; }
fi

IFS=',' read -r -a SIZES <<<"$SIZE_LIST"
[[ ${#SIZES[@]} -gt 0 ]] || { echo "No sizes provided" >&2; exit 1; }

LOG=""
RUN_CSV=""
STAT_CSV=""
AGENT_PID=""
AGENT_STARTED_BY_SCRIPT=0
SWEEP_HEARTBEAT_PID=""
DEBUG_PROFILE_TARGET_INDEX=1

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"
}

run_with_keepalive() {
  local interval=$1
  local label=$2
  shift 2

  (
    while true; do
      sleep "$interval"
      log "$label keepalive"
    done
  ) &
  local keepalive_pid=$!

  set +e
  "$@"
  local rc=$?
  set -e

  kill "$keepalive_pid" >/dev/null 2>&1 || true
  wait "$keepalive_pid" 2>/dev/null || true
  return "$rc"
}

start_sweep_heartbeat() {
  local interval=${1:-60}
  if [[ -n "$SWEEP_HEARTBEAT_PID" ]] && kill -0 "$SWEEP_HEARTBEAT_PID" 2>/dev/null; then
    return 0
  fi
  (
    while true; do
      sleep "$interval"
      log "sweep heartbeat"
    done
  ) &
  SWEEP_HEARTBEAT_PID=$!
}

stop_sweep_heartbeat() {
  if [[ -n "$SWEEP_HEARTBEAT_PID" ]]; then
    kill "$SWEEP_HEARTBEAT_PID" >/dev/null 2>&1 || true
    wait "$SWEEP_HEARTBEAT_PID" 2>/dev/null || true
    SWEEP_HEARTBEAT_PID=""
  fi
}

debug_target_name_from_file() {
  local targets_file=$1
  local index=$2
  awk -v idx="$index" 'NF {c++; if (c == idx) {print; exit}}' "$targets_file"
}

debug_target_pid_from_name() {
  local name=$1
  docker inspect --format '{{.State.Pid}}' "$name" 2>/dev/null | awk 'NF {print; exit}'
}

debug_profile_enable() {
  local pid=$1
  local out_json=$2
  agent_fetch_json "$ADMIN_BASE_URL/admin/profile/enable?pid=$pid" "$out_json"
}

debug_profile_disable() {
  local pid=$1
  local out_json=$2
  agent_fetch_json "$ADMIN_BASE_URL/admin/profile/disable?pid=$pid" "$out_json"
}

debug_report_profile() {
  local profile_json=$1
  local size=$2
  local run=$3
  local target_name=$4
  local target_pid=$5
  python3 - "$profile_json" "$size" "$run" "$target_name" "$target_pid" <<'PY'
import json
import pathlib
import sys
import urllib.request

profile_path, size, run, target_name, target_pid = sys.argv[1:6]
env_path = pathlib.Path(".dbg/fpm-bottleneck.env")
url = "http://127.0.0.1:7777/event"
session = "fpm-bottleneck"
try:
    for line in env_path.read_text(encoding="utf-8").splitlines():
        if line.startswith("DEBUG_SERVER_URL="):
            url = line.split("=", 1)[1].strip()
        elif line.startswith("DEBUG_SESSION_ID="):
            session = line.split("=", 1)[1].strip()
except Exception:
    pass
payload = json.load(open(profile_path, encoding="utf-8"))
event = {
    "sessionId": session,
    "runId": "pre-fix",
    "hypothesisId": "A",
    "location": "run_fpm_agent_scale_sweep.sh:profile",
    "msg": "[DEBUG] runtime profile snapshot",
    "data": {
        "size": int(size),
        "run": int(run),
        "target_name": target_name,
        "target_pid": int(target_pid),
        "handler_profile": payload.get("handler_profile", {}),
        "handler_profile_ok": payload.get("handler_profile_ok", False),
        "manager_profile": payload.get("manager_profile", {}),
        "manager_profile_ok": payload.get("manager_profile_ok", False),
    },
}
req = urllib.request.Request(
    url,
    data=json.dumps(event).encode(),
    headers={"Content-Type": "application/json"},
)
try:
    urllib.request.urlopen(req, timeout=5).read()
except Exception:
    pass
PY
}

debug_report_worker_delta() {
  local before_json=$1
  local after_json=$2
  local size=$3
  local run=$4
  python3 - "$before_json" "$after_json" "$size" "$run" <<'PY'
import json
import pathlib
import sys
import urllib.request

before_path, after_path, size, run = sys.argv[1:5]
env_path = pathlib.Path(".dbg/fpm-bottleneck.env")
url = "http://127.0.0.1:7777/event"
session = "fpm-bottleneck"
try:
    for line in env_path.read_text(encoding="utf-8").splitlines():
        if line.startswith("DEBUG_SERVER_URL="):
            url = line.split("=", 1)[1].strip()
        elif line.startswith("DEBUG_SESSION_ID="):
            session = line.split("=", 1)[1].strip()
except Exception:
    pass

before = json.load(open(before_path, encoding="utf-8"))
after = json.load(open(after_path, encoding="utf-8"))

def to_map(payload):
    out = {}
    for item in payload.get("workers", []):
        remote = item.get("remote")
        if remote:
            out[remote] = item
    return out

bm = to_map(before)
am = to_map(after)
delta = []
for remote, after_item in am.items():
    before_item = bm.get(remote, {})
    bst = before_item.get("stats", {}) if isinstance(before_item, dict) else {}
    ast = after_item.get("stats", {}) if isinstance(after_item, dict) else {}
    delta.append({
        "remote": remote,
        "cookie": after_item.get("cookie"),
        "cpu": after_item.get("cpu"),
        "received_delta": int(ast.get("RoutesReceived", 0)) - int(bst.get("RoutesReceived", 0)),
        "handled_delta": int(ast.get("RoutesHandled", 0)) - int(bst.get("RoutesHandled", 0)),
        "filtered_delta": int(ast.get("RoutesFiltered", 0)) - int(bst.get("RoutesFiltered", 0)),
        "errors_delta": int(ast.get("Errors", 0)) - int(bst.get("Errors", 0)),
    })
delta.sort(key=lambda x: (-x["handled_delta"], x["remote"]))
event = {
    "sessionId": session,
    "runId": "pre-fix",
    "hypothesisId": "B",
    "location": "run_fpm_agent_scale_sweep.sh:workers",
    "msg": "[DEBUG] worker delta snapshot",
    "data": {
        "size": int(size),
        "run": int(run),
        "active_before": int(before.get("active_connections", 0)),
        "active_after": int(after.get("active_connections", 0)),
        "workers": delta,
    },
}
req = urllib.request.Request(
    url,
    data=json.dumps(event).encode(),
    headers={"Content-Type": "application/json"},
)
try:
    urllib.request.urlopen(req, timeout=5).read()
except Exception:
    pass
PY
}

container_count() {
  docker ps --format '{{.Names}}' \
    | awk -v re="$NAME_REGEX" '$0 ~ re {c++} END {print c+0}'
}

netns_count() {
  ip netns list | wc -l | tr -d ' '
}

run_clean_and_assert() {
  local scope=$1
  bash "$DELNET_SCRIPT" >>"$LOG" 2>&1
  local containers=0
  local netns=0
  local i
  for i in $(seq 1 60); do
    containers=$(container_count)
    netns=$(netns_count)
    if [[ "$containers" == "0" && "$netns" == "0" ]]; then
      break
    fi
    if (( i == 10 || i == 20 || i == 30 || i == 40 || i == 50 )); then
      log "$scope clean_retry pass=$i containers=$containers netns=$netns"
      docker ps -aq | xargs -r docker rm -f >>"$LOG" 2>&1 || true
    fi
    sleep 2
  done
  log "$scope clean_verify containers=$containers netns=$netns"
  if [[ "$containers" != "0" || "$netns" != "0" ]]; then
    log "$scope clean_verify_failed containers=$containers netns=$netns"
    exit 1
  fi
}

prepare_targets() {
  local out_file=$1
  local -a args=(
    install
    --n-node "$ACTIVE_TARGETS"
    --pick "$PICK_MODE"
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --start "$START_IP"
    --nexthop "$NEXTHOP"
    --save-targets "$out_file"
    --no-exclude
    --dry-run
  )
  [[ -n "$SEED" ]] && args+=(--seed "$SEED")
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  bash "$INJECT_SCRIPT" "${args[@]}" >/dev/null 2>&1
}

run_install() {
  local out_run=$1
  local targets_file="$out_run/install.targets"
  local state_file="$out_run/sharp.state"
  local -a args=(
    install
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --start "$START_IP"
    --nexthop "$NEXTHOP"
    --state-file "$state_file"
    --no-exclude
  )
  if [[ -f "${PREPARED_TARGETS_FILE:-}" ]]; then
    args+=(--targets-file "$PREPARED_TARGETS_FILE")
    cp "$PREPARED_TARGETS_FILE" "$targets_file"
  else
    args+=(--n-node "$ACTIVE_TARGETS" --pick "$PICK_MODE" --save-targets "$targets_file")
  fi
  [[ -n "$SEED" ]] && args+=(--seed "$SEED")
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  bash "$INJECT_SCRIPT" "${args[@]}" >"$out_run/install.csv" 2>"$out_run/install.stderr"
}

run_remove() {
  local out_run=$1
  local targets_file="$out_run/install.targets"
  local -a args=(
    remove
    --targets-file "$targets_file"
    --start "$START_IP"
    --count "$ROUTES_PER_TARGET"
    --jobs "$INJECT_JOBS"
    --no-exclude
  )
  [[ -n "$TABLE" ]] && args+=(--table "$TABLE")
  [[ -n "$INSTANCE" ]] && args+=(--instance "$INSTANCE")
  bash "$INJECT_SCRIPT" "${args[@]}" >"$out_run/remove.csv" 2>"$out_run/remove.stderr"
}

csv_ok_targets() {
  local csv_path=$1
  awk -F, 'NR>1 && $4=="0" {c++} END {print c+0}' "$csv_path"
}

agent_fetch_json() {
  local url=$1
  local out_file=$2
  python3 - "$url" "$out_file" "$ADMIN_HTTP_TIMEOUT" <<'PY'
import json
import sys
import urllib.request

url, out_file, timeout_sec = sys.argv[1], sys.argv[2], int(sys.argv[3])
with urllib.request.urlopen(url, timeout=timeout_sec) as resp:
    data = json.load(resp)
with open(out_file, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2, sort_keys=True)
PY
}

agent_fetch_install_window_json() {
  local out_file=$1
  agent_fetch_json "$ADMIN_BASE_URL/admin/install_window" "$out_file"
}

agent_post_json() {
  local url=$1
  local out_file=$2
  python3 - "$url" "$out_file" "$ADMIN_HTTP_TIMEOUT" <<'PY'
import json
import sys
import urllib.request

url, out_file, timeout_sec = sys.argv[1], sys.argv[2], int(sys.argv[3])
req = urllib.request.Request(url, method="POST")
with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
    data = json.load(resp)
with open(out_file, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2, sort_keys=True)
PY
}

agent_post_text() {
  local url=$1
  local out_file=$2
  python3 - "$url" "$out_file" "$ADMIN_HTTP_TIMEOUT" <<'PY'
import sys
import urllib.request

url, out_file, timeout_sec = sys.argv[1], sys.argv[2], int(sys.argv[3])
req = urllib.request.Request(url, method="POST")
with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
    data = resp.read().decode("utf-8", errors="replace")
with open(out_file, "w", encoding="utf-8") as fh:
    fh.write(data)
PY
}

agent_post_json_optional() {
  local url=$1
  local out_file=$2
  if agent_post_json "$url" "$out_file" >/dev/null 2>&1; then
    return 0
  fi
  cat >"$out_file" <<'EOF'
{
  "ok": false,
  "skipped": true,
  "reason": "endpoint unavailable"
}
EOF
  return 1
}

agent_reset_install_window() {
  local out_file=$1
  agent_post_text "$ADMIN_BASE_URL/admin/install_window/reset" "$out_file"
}

agent_wait_for_install_window() {
  local expected_count=$1
  local out_json=$2
  local out_txt=$3
  local timeout_sec=$4
  python3 - "$ADMIN_BASE_URL/admin/install_window" "$expected_count" "$out_json" "$out_txt" "$timeout_sec" <<'PY'
import json
import sys
import time
import urllib.request

url, expected_count, out_json, out_txt, timeout_sec = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5])
deadline = time.time() + timeout_sec
last = {}
while time.time() <= deadline:
    with urllib.request.urlopen(url, timeout=5) as resp:
        last = json.load(resp)
    enabled = bool(last.get("enabled"))
    count = int(last.get("count", 0) or 0)
    done = bool(last.get("done"))
    if enabled and done and count >= expected_count:
        with open(out_json, "w", encoding="utf-8") as fh:
            json.dump(last, fh, indent=2, sort_keys=True)
        with open(out_txt, "w", encoding="utf-8") as fh:
            fh.write(f"expected_count={expected_count}\n")
            fh.write(f"count={count}\n")
            fh.write(f"window_ms={int(last.get('window_ms', 0) or 0)}\n")
            fh.write(f"idle_ms={int(last.get('idle_ms', 0) or 0)}\n")
            fh.write(f"done={str(done).lower()}\n")
        sys.exit(0)
    time.sleep(1)

with open(out_json, "w", encoding="utf-8") as fh:
    json.dump(last, fh, indent=2, sort_keys=True)
with open(out_txt, "w", encoding="utf-8") as fh:
    fh.write(f"expected_count={expected_count}\n")
    fh.write(f"count={int(last.get('count', 0) or 0)}\n")
    fh.write(f"window_ms={int(last.get('window_ms', 0) or 0)}\n")
    fh.write(f"idle_ms={int(last.get('idle_ms', 0) or 0)}\n")
    fh.write(f"done={str(bool(last.get('done'))).lower()}\n")
sys.exit(1)
PY
}

agent_install_window_enabled() {
  local tmp_json
  tmp_json=$(mktemp)
  if ! agent_fetch_install_window_json "$tmp_json" >/dev/null 2>&1; then
    rm -f "$tmp_json"
    return 1
  fi
  python3 - "$tmp_json" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
sys.exit(0 if data.get("enabled") else 1)
PY
  local rc=$?
  rm -f "$tmp_json"
  return "$rc"
}

agent_summary_values() {
  local json_file=$1
  python3 - "$json_file" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
summary = data.get("summary", {})
total_maps = summary.get("total_maps")
if total_maps is None:
    fib_dir = summary.get("fib_dir", {})
    total_maps = fib_dir.get("current")
if total_maps is None:
    total_maps = summary.get("total_routers", 0)
print(
    f"{int(total_maps or 0)},"
    f"{int(summary.get('total_routes', 0))},"
    f"{int(summary.get('if2rid', {}).get('current', 0))},"
    f"{int(summary.get('if2rid', {}).get('max', 0))}"
)
PY
}

agent_admin_ready() {
  local tmp_json
  tmp_json=$(mktemp)
  if agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$tmp_json" >/dev/null 2>&1; then
    rm -f "$tmp_json"
    return 0
  fi
  rm -f "$tmp_json"
  return 1
}

agent_wait_ready() {
  local out_json=$1
  local deadline=$((SECONDS + AGENT_READY_TIMEOUT))
  while (( SECONDS <= deadline )); do
    if agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$out_json" >/dev/null 2>&1; then
      return 0
    fi
    if [[ -n "$AGENT_PID" ]] && ! kill -0 "$AGENT_PID" 2>/dev/null; then
      log "agent exited before admin became ready"
      return 1
    fi
    sleep 1
  done
  return 1
}

agent_wait_for_maps() {
  local expected_maps=$1
  local out_json=$2
  local out_txt=$3
  local deadline=$((SECONDS + AGENT_READY_TIMEOUT))
  local maps=0 routes=0 if2rid_cur=0 if2rid_max=0
  while (( SECONDS <= deadline )); do
    if agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$out_json" >/dev/null 2>&1; then
      IFS=',' read -r maps routes if2rid_cur if2rid_max < <(agent_summary_values "$out_json")
      if (( maps >= expected_maps )); then
        {
          echo "expected_maps=$expected_maps"
          echo "maps=$maps"
          echo "routes=$routes"
          echo "if2rid_current=$if2rid_cur"
          echo "if2rid_max=$if2rid_max"
        } >"$out_txt"
        return 0
      fi
    fi
    sleep 1
  done
  {
    echo "expected_maps=$expected_maps"
    echo "maps=$maps"
    echo "routes=$routes"
    echo "if2rid_current=$if2rid_cur"
    echo "if2rid_max=$if2rid_max"
  } >"$out_txt"
  return 1
}

agent_wait_for_routes() {
  local expected_routes=$1
  local out_json=$2
  local out_txt=$3
  local timeout_sec=$4
  local deadline=$((SECONDS + timeout_sec))
  local maps=0 routes=0 if2rid_cur=0 if2rid_max=0
  while (( SECONDS <= deadline )); do
    if agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$out_json" >/dev/null 2>&1; then
      IFS=',' read -r maps routes if2rid_cur if2rid_max < <(agent_summary_values "$out_json")
      if (( routes == expected_routes )); then
        {
          echo "expected_routes=$expected_routes"
          echo "maps=$maps"
          echo "routes=$routes"
          echo "if2rid_current=$if2rid_cur"
          echo "if2rid_max=$if2rid_max"
        } >"$out_txt"
        return 0
      fi
    fi
    sleep 1
  done
  {
    echo "expected_routes=$expected_routes"
    echo "maps=$maps"
    echo "routes=$routes"
    echo "if2rid_current=$if2rid_cur"
    echo "if2rid_max=$if2rid_max"
  } >"$out_txt"
  return 1
}

copy_prepared_targets_for_run() {
  local out_run=$1
  if [[ -f "${PREPARED_TARGETS_FILE:-}" ]]; then
    cp "$PREPARED_TARGETS_FILE" "$out_run/install.targets"
  fi
}

capture_target_route_state() {
  local targets_file=$1
  local workers_json=$2
  local agent_json=$3
  local out_json=$4
  python3 - "$targets_file" "$workers_json" "$agent_json" "$out_json" <<'PY'
import json
import re
import sys

targets_path, workers_path, agent_path, out_path = sys.argv[1:5]

def target_ip(name: str) -> str:
    m = re.search(r'_(\d+)$', name)
    if not m:
        return ""
    return f"10.255.0.{int(m.group(1))}"

targets = [
    line.strip()
    for line in open(targets_path, encoding="utf-8")
    if line.strip() and not line.lstrip().startswith("#")
]
workers = json.load(open(workers_path, encoding="utf-8"))
agent = json.load(open(agent_path, encoding="utf-8"))

worker_by_ip = {}
for item in workers.get("workers", []):
    remote = item.get("remote", "")
    ip = remote.split(":", 1)[0]
    if ip:
        worker_by_ip[ip] = {
            "cookie": item.get("cookie"),
            "cpu": item.get("cpu"),
            "remote": remote,
        }

routes_by_cookie = {
    item.get("Cookie"): {
        "count": int(item.get("Count", 0)),
        "rid": item.get("RID"),
    }
    for item in agent.get("routers", [])
}

entries = []
missing = []
selected_total_routes = 0
selected_nonzero_targets = 0
matched_targets = 0
for name in targets:
    ip = target_ip(name)
    worker = worker_by_ip.get(ip)
    cookie = worker.get("cookie") if worker else None
    route_info = routes_by_cookie.get(cookie, {}) if cookie is not None else {}
    routes = int(route_info.get("count", 0))
    if worker:
      matched_targets += 1
    else:
      missing.append(name)
    if routes > 0:
      selected_nonzero_targets += 1
    selected_total_routes += routes
    entries.append({
        "name": name,
        "target_ip": ip,
        "matched": worker is not None,
        "remote": worker.get("remote") if worker else "",
        "cpu": worker.get("cpu") if worker else None,
        "cookie": cookie,
        "rid": route_info.get("rid"),
        "routes": routes,
    })

payload = {
    "summary": {
        "selected_targets": len(targets),
        "matched_targets": matched_targets,
        "missing_targets": missing,
        "selected_total_routes": selected_total_routes,
        "selected_nonzero_targets": selected_nonzero_targets,
    },
    "targets": entries,
}
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2, sort_keys=True)
PY
}

target_route_summary_values() {
  local json_file=$1
  python3 - "$json_file" <<'PY'
import json
import sys

payload = json.load(open(sys.argv[1], encoding="utf-8"))
summary = payload.get("summary", {})
print(
    f"{int(summary.get('selected_total_routes', 0))},"
    f"{int(summary.get('selected_nonzero_targets', 0))},"
    f"{int(summary.get('matched_targets', 0))},"
    f"{int(summary.get('selected_targets', 0))}"
)
PY
}

all_container_names() {
  docker ps --format '{{.Names}}' \
    | awk -v re="$NAME_REGEX" '$0 ~ re {print $0}' \
    | sort -u
}

agent_wait_for_target_routes_zero() {
  local targets_file=$1
  local out_json=$2
  local out_txt=$3
  local timeout_sec=$4
  local deadline=$((SECONDS + timeout_sec))
  local tmp_workers tmp_agent
  local selected_total=0 selected_nonzero=0 matched_targets=0 selected_targets=0
  tmp_workers=$(mktemp)
  tmp_agent=$(mktemp)
  while (( SECONDS <= deadline )); do
    if agent_fetch_json "$ADMIN_BASE_URL/admin/fpm/workers" "$tmp_workers" >/dev/null 2>&1 \
      && agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$tmp_agent" >/dev/null 2>&1; then
      capture_target_route_state "$targets_file" "$tmp_workers" "$tmp_agent" "$out_json"
      IFS=',' read -r selected_total selected_nonzero matched_targets selected_targets < <(target_route_summary_values "$out_json")
      if (( selected_total == 0 )); then
        {
          echo "selected_targets=$selected_targets"
          echo "matched_targets=$matched_targets"
          echo "selected_nonzero_targets=$selected_nonzero"
          echo "selected_total_routes=$selected_total"
        } >"$out_txt"
        rm -f "$tmp_workers" "$tmp_agent"
        return 0
      fi
    fi
    sleep 1
  done
  {
    echo "selected_targets=$selected_targets"
    echo "matched_targets=$matched_targets"
    echo "selected_nonzero_targets=$selected_nonzero"
    echo "selected_total_routes=$selected_total"
  } >"$out_txt"
  rm -f "$tmp_workers" "$tmp_agent"
  return 1
}

sample_prefixes() {
  python3 - "$START_IP" "$ROUTES_PER_TARGET" <<'PY'
import ipaddress
import sys

start = int(ipaddress.IPv4Address(sys.argv[1]))
count = int(sys.argv[2])
indexes = sorted(set([0, max(0, count // 2), max(0, count - 1)]))
for idx in indexes:
    print(str(ipaddress.IPv4Address(start + idx)))
PY
}

verify_target_prefix_absent() {
  local targets_file=$1
  local out_csv=$2
  local out_txt=$3
  local checked=0
  local bad=0
  local prefixes=()
  mapfile -t prefixes < <(sample_prefixes)
  {
    echo 'name,prefix,present,output'
    while IFS= read -r name; do
      [[ -z ${name// } ]] && continue
      for prefix in "${prefixes[@]}"; do
        local raw=""
        local route_cmd=""
        if [[ -n "$TABLE" ]]; then
          route_cmd="ip -4 route show table $TABLE ${prefix}/32 2>/dev/null || true"
        else
          route_cmd="ip -4 route show ${prefix}/32 2>/dev/null || true"
        fi
        raw=$(docker exec "$name" sh -lc "$route_cmd" 2>/dev/null || true)
        raw=$(printf '%s' "$raw" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')
        checked=$((checked + 1))
        local present=0
        [[ -n ${raw// } ]] && present=1
        [[ $present -eq 1 ]] && bad=$((bad + 1))
        raw=${raw//\"/\"\"}
        printf '%s,%s,%s,"%s"\n' "$name" "$prefix" "$present" "$raw"
      done
    done <"$targets_file"
  } >"$out_csv"
  {
    echo "targets_file=$targets_file"
    echo "checked=$checked"
    echo "bad=$bad"
    echo "prefixes=$(printf '%s ' "${prefixes[@]}" | sed 's/ $//')"
  } >"$out_txt"
  [[ $bad -eq 0 ]]
}

wait_for_target_prefix_absent() {
  local targets_file=$1
  local out_csv=$2
  local out_txt=$3
  local timeout_sec=$4
  local deadline=$((SECONDS + timeout_sec))
  while (( SECONDS <= deadline )); do
    if verify_target_prefix_absent "$targets_file" "$out_csv" "$out_txt"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

verify_global_prefix_absent() {
  local out_csv=$1
  local out_txt=$2
  local checked=0
  local bad=0
  local matched_total=0

  {
    echo 'name,matched_count,examples'
    while IFS= read -r name; do
      [[ -z ${name// } ]] && continue
      local raw=""
      local route_cmd=""
      local result=""
      local matched=0
      local examples=""
      if [[ -n "$TABLE" ]]; then
        route_cmd="ip -4 route show table $TABLE 2>/dev/null || true"
      else
        route_cmd="ip -4 route show 2>/dev/null || true"
      fi
      raw=$(docker exec "$name" sh -lc "$route_cmd" 2>/dev/null || true)
      result=$(printf '%s' "$raw" | python3 - "$START_IP" "$ROUTES_PER_TARGET" <<'PY'
import ipaddress
import re
import sys

start = int(ipaddress.IPv4Address(sys.argv[1]))
count = int(sys.argv[2])
end = start + count - 1
matched = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    m = re.match(r'^(\d+\.\d+\.\d+\.\d+)(?:/(\d+))?\b', line)
    if not m:
        continue
    prefix = m.group(1)
    plen = int(m.group(2) or "32")
    if plen != 32:
        continue
    value = int(ipaddress.IPv4Address(prefix))
    if start <= value <= end:
        matched.append(prefix)
examples = " ".join(matched[:5])
print(f"{len(matched)}|{examples}")
PY
)
      matched=${result%%|*}
      examples=${result#*|}
      [[ "$matched" =~ ^[0-9]+$ ]] || matched=0
      checked=$((checked + 1))
      matched_total=$((matched_total + matched))
      if (( matched > 0 )); then
        bad=$((bad + 1))
      fi
      examples=${examples//\"/\"\"}
      printf '%s,%s,"%s"\n' "$name" "$matched" "$examples"
    done < <(all_container_names)
  } >"$out_csv"

  {
    echo "scope=global"
    echo "checked=$checked"
    echo "bad=$bad"
    echo "matched_total=$matched_total"
  } >"$out_txt"

  [[ $bad -eq 0 ]]
}

wait_for_global_prefix_absent() {
  local out_csv=$1
  local out_txt=$2
  local timeout_sec=$3
  local deadline=$((SECONDS + timeout_sec))
  while (( SECONDS <= deadline )); do
    if verify_global_prefix_absent "$out_csv" "$out_txt"; then
      return 0
    fi
    sleep 1
  done
  return 1
}

build_ebpf_target_cond() {
  local target_spec=$1
  local cond="0"
  local t
  IFS=',' read -r -a _targets <<<"$target_spec"
  for t in "${_targets[@]}"; do
    t="${t// }"
    [[ -z "$t" ]] && continue
    if [[ "$t" =~ ^[0-9]+$ ]]; then
      cond="$cond || pid == $t"
    elif [[ "$t" =~ ^[a-zA-Z0-9._-]+$ ]]; then
      cond="$cond || comm == \"$t\""
    else
      echo "invalid ebpf target: $t" >&2
      exit 1
    fi
  done
  printf '%s' "$cond"
}

resolve_ebpf_target() {
  if [[ "$EBPF_TARGET" != "auto" ]]; then
    printf '%s' "$EBPF_TARGET"
    return 0
  fi
  if [[ -n "$AGENT_PID" ]] && kill -0 "$AGENT_PID" 2>/dev/null; then
    printf '%s' "$AGENT_PID"
  else
    printf '%s' "fpm-agent"
  fi
}

start_ebpf_probe() {
  local out_run=$1
  local bt_file="$out_run/ebpf_window.bt"
  local target_spec
  local target_cond
  target_spec=$(resolve_ebpf_target)
  target_cond=$(build_ebpf_target_cond "$target_spec")
  sed \
    -e "s/{{TARGET_COND}}/${target_cond}/g" \
    -e "s/{{IDLE_MS}}/${EBPF_IDLE_MS}/g" \
    -e "s/{{MAX_SEC}}/${EBPF_MAX_SEC}/g" \
    "$EBPF_WINDOW_TMPL" >"$bt_file"
  printf 'target=%s\n' "$target_spec" >"$out_run/ebpf_probe.txt"
  bpftrace -q "$bt_file" >"$out_run/ebpf_window.raw" 2>"$out_run/ebpf_window.err" &
  EBPF_PROBE_PID=$!
  local i
  for i in $(seq 1 "$EBPF_READY_TIMEOUT"); do
    if grep -q "READY" "$out_run/ebpf_window.raw" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$EBPF_PROBE_PID" 2>/dev/null; then
      log "ebpf_probe exited prematurely, see $out_run/ebpf_window.err"
      EBPF_PROBE_PID=""
      return 1
    fi
    sleep 1
  done
  log "ebpf_probe did not become READY within ${EBPF_READY_TIMEOUT}s"
  kill "$EBPF_PROBE_PID" 2>/dev/null || true
  wait "$EBPF_PROBE_PID" 2>/dev/null || true
  EBPF_PROBE_PID=""
  return 1
}

finish_ebpf_probe() {
  local out_run=$1
  if [[ -z "${EBPF_PROBE_PID:-}" ]]; then
    return 0
  fi
  local deadline=$((SECONDS + EBPF_MAX_SEC + 10))
  while kill -0 "$EBPF_PROBE_PID" 2>/dev/null; do
    if (( SECONDS > deadline )); then
      log "ebpf_probe timeout, killing"
      kill "$EBPF_PROBE_PID" 2>/dev/null || true
      break
    fi
    sleep 1
  done
  wait "$EBPF_PROBE_PID" 2>/dev/null || true
  EBPF_PROBE_PID=""
  parse_ebpf_probe "$out_run"
}

parse_ebpf_probe() {
  local out_run=$1
  local raw="$out_run/ebpf_window.raw"
  python3 - "$raw" "$out_run/ebpf_window.csv" <<'PY'
import re
import sys

raw_path, csv_path = sys.argv[1], sys.argv[2]
text = open(raw_path, encoding="utf-8", errors="replace").read()

def parse_ops_window(raw: str):
    m = re.search(r"FINAL\s+ops=(\d+)\s+window_ms=(\d+)", raw)
    if m:
        return int(m.group(1)), int(m.group(2))
    m = re.search(r"FINAL\s+window_ms=(\d+)", raw)
    c = re.search(r"@update_cnt(?:\[[^\]]+\])?:\s*(\d+)", raw)
    if m and c:
        return int(c.group(1)), int(m.group(1))
    return None

parsed = parse_ops_window(text)
if parsed:
    ops, window_ms = parsed
    window_s = window_ms / 1000.0
    rps = ops / window_s if window_s > 0 else 0
    with open(csv_path, "w", encoding="utf-8") as f:
        f.write("ebpf_ops,ebpf_window_ms,ebpf_window_s,ebpf_rps\n")
        f.write(f"{ops},{window_ms},{window_s:.6f},{rps:.2f}\n")
else:
    with open(csv_path, "w", encoding="utf-8") as f:
        f.write("ebpf_ops,ebpf_window_ms,ebpf_window_s,ebpf_rps\n")
        f.write("0,0,0.000000,0.00\n")
    print(f"WARNING: no FINAL line in {raw_path}", file=sys.stderr)
PY
}

build_agent_if_needed() {
  if (( BUILD_AGENT == 0 )); then
    [[ -x "$AGENT_BIN" ]] || { echo "agent binary not found or not executable: $AGENT_BIN" >&2; exit 1; }
    return 0
  fi
  mkdir -p "$(dirname "$AGENT_BIN")"
  log "building agent -> $AGENT_BIN"
  (cd "$REPO_ROOT" && go build -o "$AGENT_BIN" ./cmd/agent) >>"$LOG" 2>&1
}

start_agent() {
  local ready_json="$ROOT/agent_ready.json"
  local ready_txt="$ROOT/agent_ready.txt"
  local -a agent_env=()
  local -a agent_cmd=("$AGENT_BIN")

  if agent_admin_ready; then
    if (( REUSE_AGENT )); then
      if ! agent_install_window_enabled; then
        echo "reused agent does not have install_window enabled" >&2
        exit 1
      fi
      log "reusing already-running agent at $ADMIN_BASE_URL"
      agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$ready_json"
      {
        echo "mode=reused"
        IFS=',' read -r maps routes if2rid_cur if2rid_max < <(agent_summary_values "$ready_json")
        echo "maps=$maps"
        echo "routes=$routes"
        echo "if2rid_current=$if2rid_cur"
        echo "if2rid_max=$if2rid_max"
      } >"$ready_txt"
      return 0
    fi
    echo "agent admin is already reachable at $ADMIN_BASE_URL; stop it first or use --reuse-agent" >&2
    exit 1
  fi

  build_agent_if_needed
  if (( SETUP_BPF )); then
    log "running setup-bpf"
    bash "$SETUP_BPF_SCRIPT" >>"$LOG" 2>&1
  fi

  if [[ -n "$AGENT_GOMAXPROCS" ]]; then
    agent_env+=("FPM_AGENT_GOMAXPROCS=$AGENT_GOMAXPROCS")
  fi
  if [[ -n "$AGENT_WORKER_AFFINITY" ]]; then
    agent_env+=("FPM_AGENT_WORKER_AFFINITY=$AGENT_WORKER_AFFINITY")
  fi
  if [[ -n "$AGENT_EXECUTOR_AFFINITY" ]]; then
    agent_env+=("FPM_AGENT_EXECUTOR_AFFINITY=$AGENT_EXECUTOR_AFFINITY")
  fi
  agent_env+=(
    "FPM_AGENT_INSTALL_WINDOW=1"
    "FPM_AGENT_INSTALL_WINDOW_IDLE_MS=$INSTALL_WINDOW_IDLE_MS"
  )
  if [[ -n "$AGENT_TASKSET" ]]; then
    agent_cmd=(taskset -c "$AGENT_TASKSET" "${agent_cmd[@]}")
  fi

  log "starting agent gomaxprocs=${AGENT_GOMAXPROCS:-default} worker_affinity=${AGENT_WORKER_AFFINITY:-default} executor_affinity=${AGENT_EXECUTOR_AFFINITY:-default} taskset=${AGENT_TASKSET:-default} install_window_idle_ms=$INSTALL_WINDOW_IDLE_MS"
  env "${agent_env[@]}" "${agent_cmd[@]}" >>"$ROOT/fpm-agent.log" 2>&1 &
  AGENT_PID=$!
  AGENT_STARTED_BY_SCRIPT=1
  echo "$AGENT_PID" >"$ROOT/fpm-agent.pid"

  if ! agent_wait_ready "$ready_json"; then
    tail -n 100 "$ROOT/fpm-agent.log" >&2 || true
    exit 1
  fi
  if ! agent_install_window_enabled; then
    echo "agent started without install_window enabled" >&2
    exit 1
  fi
  {
    echo "mode=started"
    echo "pid=$AGENT_PID"
    echo "gomaxprocs=${AGENT_GOMAXPROCS:-default}"
    echo "worker_affinity=${AGENT_WORKER_AFFINITY:-default}"
    echo "executor_affinity=${AGENT_EXECUTOR_AFFINITY:-default}"
    echo "taskset=${AGENT_TASKSET:-default}"
    echo "install_window_idle_ms=$INSTALL_WINDOW_IDLE_MS"
    IFS=',' read -r maps routes if2rid_cur if2rid_max < <(agent_summary_values "$ready_json")
    echo "maps=$maps"
    echo "routes=$routes"
    echo "if2rid_current=$if2rid_cur"
    echo "if2rid_max=$if2rid_max"
  } >"$ready_txt"
}

cleanup_agent() {
  stop_sweep_heartbeat
  if (( AGENT_STARTED_BY_SCRIPT )) && [[ -n "$AGENT_PID" ]]; then
    kill "$AGENT_PID" 2>/dev/null || true
    wait "$AGENT_PID" 2>/dev/null || true
  fi
}

ready_with_repair() {
  local out_run=$1
  local result_file="$out_run/readiness_result.txt"
  local attempt stable_try bad_count repair_count=0

  run_ready_check() {
    bash "$READY_SCRIPT" --name-regex "$NAME_REGEX" --jobs "$READINESS_JOBS" --out-csv "$out_run/readiness.csv" >"$out_run/readiness.txt" 2>/dev/null
  }

  stabilize_ready_check() {
    local phase=$1
    for stable_try in $(seq 1 "$READINESS_STABILIZE_RETRIES"); do
      if run_ready_check; then
        return 0
      fi
      bad_count=$(awk -F= '/^bad=/{print $2}' "$out_run/readiness.txt" | tail -n1)
      [[ -n "$bad_count" ]] || bad_count=0
      log "readiness_stabilize phase=$phase try=$stable_try bad=$bad_count"
      sleep "$READINESS_STABILIZE_SLEEP"
    done
    return 1
  }

  if stabilize_ready_check initial; then
    echo "1,$repair_count" >"$result_file"
    return 0
  fi

  for attempt in $(seq 1 "$REPAIR_ATTEMPTS"); do
    bad_count=$(awk -F= '/^bad=/{print $2}' "$out_run/readiness.txt" | tail -n1)
    [[ -n "$bad_count" ]] || bad_count=0
    if [[ "$bad_count" == "0" ]]; then
      echo "1,$repair_count" >"$result_file"
      return 0
    fi
    awk -F, 'NR>1 && $2==0 {print $1}' "$out_run/readiness.csv" >"$out_run/bad.targets"
    log "repair attempt=$attempt bad_count=$bad_count targets=$(tr '\n' ' ' < "$out_run/bad.targets" | sed 's/ $//')"
    bash "$REPAIR_SCRIPT" start --targets-file "$out_run/bad.targets" --jobs 16 --only frr >"$out_run/repair_${attempt}.csv" 2>"$out_run/repair_${attempt}.stderr" || true
    repair_count=$((repair_count + 1))
    if stabilize_ready_check "repair_$attempt"; then
      echo "1,$repair_count" >"$result_file"
      return 0
    fi
  done

  echo "0,$repair_count" >"$result_file"
  return 1
}

enable_fpm_all() {
  local out_size=$1
  log "enable_fpm start parallel=$FPM_ENABLE_PARALLEL"
  MAX_PARALLEL="$FPM_ENABLE_PARALLEL" bash "$ENABLE_FPM_SCRIPT" >"$out_size/fpm_enable.log" 2>&1
  sleep "$FPM_SETTLE_SEC"
  log "enable_fpm done settle=${FPM_SETTLE_SEC}s"
}

append_run() {
  python3 - "$1" "$2" "$3" "$4" "$5" "$RUN_CSV" "$ROUTES_PER_TARGET" <<'PY'
import csv
import json
import pathlib
import re
import statistics
import sys

size, run, gate_ok, repair_count, out_dir, run_csv, routes_per_target = sys.argv[1:8]
out = pathlib.Path(out_dir)
routes_per_target = int(routes_per_target)

rows = list(csv.DictReader((out / "install.csv").open()))
cmd = [int(r["cmd_ms"]) for r in rows if r.get("cmd_ms") and r["cmd_ms"].isdigit()]
ok = sum(1 for r in rows if r.get("rc") == "0")
wall = re.search(r"wall_s,([0-9.]+)", (out / "install.time").read_text()).group(1)
wall_f = float(wall)
routes_total = ok * routes_per_target

remove_rows = list(csv.DictReader((out / "remove.csv").open())) if (out / "remove.csv").exists() else []
remove_ok = sum(1 for r in remove_rows if r.get("rc") == "0")

def load_json(path):
    if not path.exists():
        return {}
    return json.load(path.open(encoding="utf-8"))

def total_maps(payload):
    summary = payload.get("summary", {})
    value = summary.get("total_maps")
    if value is None:
        value = summary.get("fib_dir", {}).get("current")
    if value is None:
        value = summary.get("total_routers", 0)
    return int(value or 0)

before = load_json(out / "agent_before.json")
after_install = load_json(out / "agent_after_install.json")
after_remove = load_json(out / "agent_after_remove.json")
install_window = load_json(out / "install_window.json")
ebpf_csv = out / "ebpf_window.csv"

before_routes = int(before.get("summary", {}).get("total_routes", 0))
before_maps = total_maps(before)
after_install_routes = int(after_install.get("summary", {}).get("total_routes", 0))
after_install_maps = total_maps(after_install)
after_remove_routes = int(after_remove.get("summary", {}).get("total_routes", 0))
after_remove_maps = total_maps(after_remove)
install_window_count = int(install_window.get("count", 0) or 0)
install_window_ms = float(install_window.get("window_ms", 0) or 0)
install_window_idle_ms = int(install_window.get("idle_ms", 0) or 0)
install_window_done = "1" if install_window.get("done") else "0"
install_window_rps = install_window_count / (install_window_ms / 1000.0) if install_window_ms > 0 else 0.0

ebpf_ops = ""
ebpf_window_ms = ""
ebpf_window_s = ""
ebpf_rps = ""
if ebpf_csv.exists():
    ebpf_rows = list(csv.DictReader(ebpf_csv.open()))
    if ebpf_rows:
        er = ebpf_rows[0]
        ebpf_ops = er.get("ebpf_ops", "")
        ebpf_window_ms = er.get("ebpf_window_ms", "")
        ebpf_window_s = er.get("ebpf_window_s", "")
        ebpf_rps = er.get("ebpf_rps", "")

post_remove_ok = "1" if after_remove_routes == before_routes else "0"
agent_install_ok = "1" if after_install_routes == before_routes + routes_total else "0"

fieldnames = [
    "size", "run", "gate_ok", "repair_count",
    "targets", "ok_targets", "routes",
    "wall_s", "wall_rps", "install_window_count", "install_window_ms",
    "install_window_idle_ms", "install_window_done", "install_window_rps",
    "cmd_ms_avg", "cmd_ms_p95", "cmd_ms_max",
    "agent_maps_before", "agent_routes_before",
    "agent_maps_after_install", "agent_routes_after_install", "agent_install_ok",
    "ebpf_ops", "ebpf_window_ms", "ebpf_window_s", "ebpf_rps",
    "remove_targets", "remove_ok_targets",
    "agent_maps_after_remove", "agent_routes_after_remove", "post_remove_ok",
    "out_dir",
]
with open(run_csv, "a", newline="", encoding="utf-8") as fh:
    w = csv.DictWriter(fh, fieldnames=fieldnames)
    w.writerow({
        "size": size,
        "run": run,
        "gate_ok": gate_ok,
        "repair_count": repair_count,
        "targets": len(rows),
        "ok_targets": ok,
        "routes": routes_total,
        "wall_s": f"{wall_f:.6f}",
        "wall_rps": f"{routes_total / wall_f:.2f}" if wall_f > 0 else "0.00",
        "install_window_count": install_window_count,
        "install_window_ms": f"{install_window_ms:.3f}",
        "install_window_idle_ms": install_window_idle_ms,
        "install_window_done": install_window_done,
        "install_window_rps": f"{install_window_rps:.2f}",
        "cmd_ms_avg": f"{statistics.mean(cmd):.2f}" if cmd else "",
        "cmd_ms_p95": f"{statistics.quantiles(cmd, n=20, method='inclusive')[18]:.2f}" if len(cmd) >= 2 else (f"{cmd[0]:.2f}" if cmd else ""),
        "cmd_ms_max": max(cmd) if cmd else "",
        "agent_maps_before": before_maps,
        "agent_routes_before": before_routes,
        "agent_maps_after_install": after_install_maps,
        "agent_routes_after_install": after_install_routes,
        "agent_install_ok": agent_install_ok,
        "ebpf_ops": ebpf_ops,
        "ebpf_window_ms": ebpf_window_ms,
        "ebpf_window_s": ebpf_window_s,
        "ebpf_rps": ebpf_rps,
        "remove_targets": len(remove_rows),
        "remove_ok_targets": remove_ok,
        "agent_maps_after_remove": after_remove_maps,
        "agent_routes_after_remove": after_remove_routes,
        "post_remove_ok": post_remove_ok,
        "out_dir": out_dir,
    })
PY
}

append_stats() {
  python3 - "$1" "$2" "$3" "$4" "$REPEATS" "$RUN_CSV" "$STAT_CSV" <<'PY'
import csv
import statistics
import sys

size, build_mode, build_seconds, container_count, repeats, run_csv, stat_csv = sys.argv[1:8]
rows = [r for r in csv.DictReader(open(run_csv, newline="", encoding="utf-8")) if r["size"] == size]
install_window_rps = [float(r["install_window_rps"]) for r in rows]
install_window_ms = [float(r["install_window_ms"]) for r in rows if r["install_window_ms"]]
wall_rps = [float(r["wall_rps"]) for r in rows]
wall_s = [float(r["wall_s"]) for r in rows]
cmd_avg = [float(r["cmd_ms_avg"]) for r in rows if r["cmd_ms_avg"]]
ebpf_rps = [float(r["ebpf_rps"]) for r in rows if r["ebpf_rps"] and float(r["ebpf_rps"]) > 0]
ebpf_window_s = [float(r["ebpf_window_s"]) for r in rows if r["ebpf_window_s"] and float(r["ebpf_window_s"]) > 0]
post_remove_fail_runs = sum(1 for r in rows if r["post_remove_ok"] == "0")
agent_install_fail_runs = sum(1 for r in rows if r["agent_install_ok"] == "0")
install_window_not_done_runs = sum(1 for r in rows if r["install_window_done"] != "1")
mn_install = min(install_window_rps)
mx_install = max(install_window_rps)
mn = min(wall_rps)
mx = max(wall_rps)
fieldnames = [
    "size", "build_mode", "build_seconds", "container_count", "repeats",
    "avg_install_window_rps", "min_install_window_rps", "max_install_window_rps", "spread_install_window_rps", "ratio_install_window_max_min",
    "avg_install_window_ms", "avg_wall_rps", "min_wall_rps", "max_wall_rps", "spread_wall_rps", "ratio_wall_max_min",
    "avg_wall_s", "avg_cmd_ms_avg",
    "avg_ebpf_rps", "min_ebpf_rps", "max_ebpf_rps", "avg_ebpf_window_s",
    "agent_install_fail_runs", "post_remove_fail_runs", "install_window_not_done_runs",
]
with open(stat_csv, "a", newline="", encoding="utf-8") as fh:
    w = csv.DictWriter(fh, fieldnames=fieldnames)
    w.writerow({
        "size": size,
        "build_mode": build_mode,
        "build_seconds": build_seconds,
        "container_count": container_count,
        "repeats": repeats,
        "avg_install_window_rps": f"{statistics.mean(install_window_rps):.2f}",
        "min_install_window_rps": f"{mn_install:.2f}",
        "max_install_window_rps": f"{mx_install:.2f}",
        "spread_install_window_rps": f"{(mx_install - mn_install):.2f}",
        "ratio_install_window_max_min": f"{(mx_install / mn_install):.4f}" if mn_install > 0 else "",
        "avg_install_window_ms": f"{statistics.mean(install_window_ms):.6f}" if install_window_ms else "",
        "avg_wall_rps": f"{statistics.mean(wall_rps):.2f}",
        "min_wall_rps": f"{mn:.2f}",
        "max_wall_rps": f"{mx:.2f}",
        "spread_wall_rps": f"{(mx - mn):.2f}",
        "ratio_wall_max_min": f"{(mx / mn):.4f}" if mn > 0 else "",
        "avg_wall_s": f"{statistics.mean(wall_s):.6f}",
        "avg_cmd_ms_avg": f"{statistics.mean(cmd_avg):.2f}" if cmd_avg else "",
        "avg_ebpf_rps": f"{statistics.mean(ebpf_rps):.2f}" if ebpf_rps else "",
        "min_ebpf_rps": f"{min(ebpf_rps):.2f}" if ebpf_rps else "",
        "max_ebpf_rps": f"{max(ebpf_rps):.2f}" if ebpf_rps else "",
        "avg_ebpf_window_s": f"{statistics.mean(ebpf_window_s):.6f}" if ebpf_window_s else "",
        "agent_install_fail_runs": agent_install_fail_runs,
        "post_remove_fail_runs": post_remove_fail_runs,
        "install_window_not_done_runs": install_window_not_done_runs,
    })
PY
}

trap cleanup_agent EXIT

mkdir -p "$ROOT"
LOG="$ROOT/progress.log"
RUN_CSV="$ROOT/runs.csv"
STAT_CSV="$ROOT/stats.csv"

start_sweep_heartbeat 60

printf 'size,run,gate_ok,repair_count,targets,ok_targets,routes,wall_s,wall_rps,install_window_count,install_window_ms,install_window_idle_ms,install_window_done,install_window_rps,cmd_ms_avg,cmd_ms_p95,cmd_ms_max,agent_maps_before,agent_routes_before,agent_maps_after_install,agent_routes_after_install,agent_install_ok,ebpf_ops,ebpf_window_ms,ebpf_window_s,ebpf_rps,remove_targets,remove_ok_targets,agent_maps_after_remove,agent_routes_after_remove,post_remove_ok,out_dir\n' >"$RUN_CSV"
printf 'size,build_mode,build_seconds,container_count,repeats,avg_install_window_rps,min_install_window_rps,max_install_window_rps,spread_install_window_rps,ratio_install_window_max_min,avg_install_window_ms,avg_wall_rps,min_wall_rps,max_wall_rps,spread_wall_rps,ratio_wall_max_min,avg_wall_s,avg_cmd_ms_avg,avg_ebpf_rps,min_ebpf_rps,max_ebpf_rps,avg_ebpf_window_s,agent_install_fail_runs,post_remove_fail_runs,install_window_not_done_runs\n' >"$STAT_CSV"

start_agent

if (( START_CLEAN )) && (( ! CLEAN_BETWEEN_SIZES )); then
  log "start-clean begin"
  run_clean_and_assert "start-clean"
  log "start-clean done"
fi

prev=0
for size in "${SIZES[@]}"; do
  out_size="$ROOT/s${size}"
  mkdir -p "$out_size"
  if (( CLEAN_BETWEEN_SIZES )); then
    log "size=$size clean_between_sizes begin"
    run_clean_and_assert "size=$size"
    log "size=$size clean_between_sizes done"
  fi
  if (( prev == 0 || CLEAN_BETWEEN_SIZES )); then
    build_mode="fresh"
  else
    build_mode="incremental"
  fi

  built_containers=$(container_count)
  if (( REUSE_LIVE_TOPOLOGY )) && [[ "$built_containers" == "$size" ]]; then
    build_mode="reused-live"
    build_seconds=0
    log "size=$size build_skip reuse_live_topology=1 containers=$built_containers"
  else
    log "size=$size build_mode=$build_mode image=$IMAGE start"
    build_start=$(date +%s)
    run_with_keepalive 60 "size=$size build" env DOCKER_IMAGE="$IMAGE" bash "$BUILD_SCRIPT" 1 "$size" 0 >>"$LOG" 2>&1
    build_end=$(date +%s)
    build_seconds=$((build_end - build_start))
    built_containers=$(container_count)
    log "size=$size build_done build_seconds=$build_seconds containers=$built_containers"
  fi
  if (( REQUIRE_EXACT_CONTAINER_COUNT )) && [[ "$built_containers" != "$size" ]]; then
    log "size=$size build_count_mismatch expected=$size actual=$built_containers"
    exit 1
  fi

  preflight_dir="$out_size/preflight"
  mkdir -p "$preflight_dir"
  log "size=$size preflight_readiness start"
  ready_with_repair "$preflight_dir" || true
  preflight_gate_info=$(cat "$preflight_dir/readiness_result.txt")
  preflight_gate_ok=${preflight_gate_info%,*}
  preflight_repair_count=${preflight_gate_info#*,}
  log "size=$size preflight_readiness gate_ok=$preflight_gate_ok repair_count=$preflight_repair_count"
  [[ "$preflight_gate_ok" == "1" ]] || {
    log "size=$size preflight_readiness failed after repair"
    exit 1
  }

  enable_fpm_all "$out_size"
  if ! agent_wait_for_maps "$built_containers" "$out_size/agent_maps_ready.json" "$out_size/agent_maps_ready.txt"; then
    log "size=$size agent maps not ready for expected_maps=$built_containers"
    exit 1
  fi
  log "size=$size agent maps ready"

  PREPARED_TARGETS_FILE="$out_size/prepared.targets"
  prepare_targets "$PREPARED_TARGETS_FILE"
  log "size=$size targets prepared -> $PREPARED_TARGETS_FILE"

  for run in $(seq 1 "$REPEATS"); do
    out_run="$out_size/run${run}"
    mkdir -p "$out_run"

    log "size=$size run=$run readiness start"
    ready_with_repair "$out_run" || true
    gate_info=$(cat "$out_run/readiness_result.txt")
    gate_ok=${gate_info%,*}
    repair_count=${gate_info#*,}
    log "size=$size run=$run readiness gate_ok=$gate_ok repair_count=$repair_count"
    [[ "$gate_ok" == "1" ]] || { log "size=$size run=$run readiness failed after repair"; exit 1; }

    if ! verify_global_prefix_absent "$out_run/global_before.csv" "$out_run/global_before.txt"; then
      global_bad_before=$(awk -F= '/^bad=/{print $2}' "$out_run/global_before.txt" | tail -n1)
      global_matched_before=$(awk -F= '/^matched_total=/{print $2}' "$out_run/global_before.txt" | tail -n1)
      log "size=$size run=$run global baseline polluted bad=${global_bad_before:-unknown} matched_total=${global_matched_before:-unknown}"
      exit 1
    fi

    # Re-apply FPM after readiness/repair so containers that missed the initial
    # enable window still get connected before we measure install throughput.
    enable_fpm_all "$out_run"
    copy_prepared_targets_for_run "$out_run"

    agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$out_run/agent_after_enable.json"
    IFS=',' read -r agent_maps_after_enable agent_routes_after_enable _ _ < <(agent_summary_values "$out_run/agent_after_enable.json")
    log "size=$size run=$run agent_after_enable maps=$agent_maps_after_enable routes=$agent_routes_after_enable"
    agent_fetch_json "$ADMIN_BASE_URL/admin/fpm/workers" "$out_run/workers_after_enable.json"
    capture_target_route_state "$PREPARED_TARGETS_FILE" "$out_run/workers_after_enable.json" "$out_run/agent_after_enable.json" "$out_run/target_routes_after_enable.json"
    IFS=',' read -r selected_routes_after_enable selected_nonzero_after_enable matched_targets_after_enable selected_targets_after_enable < <(target_route_summary_values "$out_run/target_routes_after_enable.json")
    log "size=$size run=$run target_routes_after_enable selected=$selected_targets_after_enable matched=$matched_targets_after_enable total_routes=$selected_routes_after_enable nonzero_targets=$selected_nonzero_after_enable"
    if ! verify_target_prefix_absent "$PREPARED_TARGETS_FILE" "$out_run/target_prefixes_after_enable.csv" "$out_run/target_prefixes_after_enable.txt"; then
      prefix_bad_after_enable=$(awk -F= '/^bad=/{print $2}' "$out_run/target_prefixes_after_enable.txt" | tail -n1)
      log "size=$size run=$run preclean_remove start prefix_bad=${prefix_bad_after_enable:-unknown} selected_total_routes=$selected_routes_after_enable"
      run_remove "$out_run"
      if ! wait_for_target_prefix_absent "$PREPARED_TARGETS_FILE" "$out_run/target_prefixes_cleared.csv" "$out_run/target_prefixes_cleared.txt" "$ROUTE_SYNC_TIMEOUT"; then
        log "size=$size run=$run preclean_remove failed benchmark prefixes did not drain"
        exit 1
      fi
      agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$out_run/agent_after_preclean.json"
      agent_fetch_json "$ADMIN_BASE_URL/admin/fpm/workers" "$out_run/workers_after_preclean.json"
      capture_target_route_state "$PREPARED_TARGETS_FILE" "$out_run/workers_after_preclean.json" "$out_run/agent_after_preclean.json" "$out_run/target_routes_cleared.json"
      IFS=',' read -r selected_routes_cleared selected_nonzero_cleared matched_targets_cleared selected_targets_cleared < <(target_route_summary_values "$out_run/target_routes_cleared.json")
      log "size=$size run=$run preclean_remove done selected=$selected_targets_cleared matched=$matched_targets_cleared total_routes=$selected_routes_cleared nonzero_targets=$selected_nonzero_cleared"
    fi

    debug_target_name=""
    debug_target_pid=""
    debug_profile_json="$out_run/agent_profile.json"
    debug_profile_enable_json="$out_run/agent_profile_enable.json"
    debug_target_name=$(debug_target_name_from_file "$PREPARED_TARGETS_FILE" "$DEBUG_PROFILE_TARGET_INDEX" || true)
    if [[ -n "$debug_target_name" ]]; then
      debug_target_pid=$(debug_target_pid_from_name "$debug_target_name" || true)
    fi
    # #region debug-point A:runtime-profile-enable
    if [[ -n "$debug_target_pid" && "$debug_target_pid" =~ ^[0-9]+$ && "$debug_target_pid" != "0" ]]; then
      if debug_profile_enable "$debug_target_pid" "$debug_profile_enable_json" >/dev/null 2>&1; then
        log "size=$size run=$run debug_profile enable target=$debug_target_name pid=$debug_target_pid"
      else
        log "size=$size run=$run debug_profile enable_failed target=$debug_target_name pid=${debug_target_pid:-unknown}"
      fi
    else
      log "size=$size run=$run debug_profile target_unresolved index=$DEBUG_PROFILE_TARGET_INDEX"
    fi
    # #endregion

    if agent_post_json_optional "$ADMIN_BASE_URL/admin/fpm/workers/reset" "$out_run/workers_reset.json"; then
      log "size=$size run=$run workers_reset ok"
    else
      log "size=$size run=$run workers_reset unavailable, continuing with before/after snapshots"
    fi
    agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$out_run/agent_after_reset.json"
    IFS=',' read -r agent_maps_after_reset agent_routes_after_reset _ _ < <(agent_summary_values "$out_run/agent_after_reset.json")
    log "size=$size run=$run agent_after_reset maps=$agent_maps_after_reset routes=$agent_routes_after_reset"
    agent_fetch_json "$ADMIN_BASE_URL/admin/fpm/workers" "$out_run/workers_before.json"
    agent_fetch_json "$ADMIN_BASE_URL/admin/fib?format=json" "$out_run/agent_before.json"
    IFS=',' read -r agent_maps_before agent_routes_before _ _ < <(agent_summary_values "$out_run/agent_before.json")
    log "size=$size run=$run agent_before maps=$agent_maps_before routes=$agent_routes_before"
    capture_target_route_state "$PREPARED_TARGETS_FILE" "$out_run/workers_before.json" "$out_run/agent_before.json" "$out_run/target_routes_before.json"
    IFS=',' read -r selected_routes_before selected_nonzero_before matched_targets_before selected_targets_before < <(target_route_summary_values "$out_run/target_routes_before.json")
    log "size=$size run=$run target_routes_before selected=$selected_targets_before matched=$matched_targets_before total_routes=$selected_routes_before nonzero_targets=$selected_nonzero_before"
    if ! verify_target_prefix_absent "$PREPARED_TARGETS_FILE" "$out_run/target_prefixes_before.csv" "$out_run/target_prefixes_before.txt"; then
      prefix_bad_before=$(awk -F= '/^bad=/{print $2}' "$out_run/target_prefixes_before.txt" | tail -n1)
      log "size=$size run=$run target baseline polluted prefix_bad=$prefix_bad_before total_routes=$selected_routes_before"
      exit 1
    fi
    if (( EBPF_PROBE_ENABLED )); then
      if ! start_ebpf_probe "$out_run"; then
        log "size=$size run=$run ebpf_probe start failed, falling back to wall time only"
      fi
    fi
    if ! agent_reset_install_window "$out_run/install_window_reset.txt"; then
      log "size=$size run=$run install_window reset failed"
      exit 1
    fi
    start_ns=$(date +%s%N)
    run_install "$out_run"
    end_ns=$(date +%s%N)
    python3 - <<PY >"$out_run/install.time"
start_ns = int("$start_ns")
end_ns = int("$end_ns")
print(f"wall_s,{(end_ns - start_ns)/1e9:.6f}")
PY

    ok_targets=$(csv_ok_targets "$out_run/install.csv")
    install_expected_count=$((ok_targets * ROUTES_PER_TARGET))
    expected_routes=$((agent_routes_before + ok_targets * ROUTES_PER_TARGET))
    if (( EBPF_PROBE_ENABLED )) && [[ -n "${EBPF_PROBE_PID:-}" ]]; then
      finish_ebpf_probe "$out_run"
      log "size=$size run=$run ebpf_probe done"
    fi
    agent_fetch_json "$ADMIN_BASE_URL/admin/fpm/workers" "$out_run/workers_after_install.json"
    debug_report_worker_delta "$out_run/workers_before.json" "$out_run/workers_after_install.json" "$size" "$run"
    # #region debug-point A:runtime-profile-disable
    if [[ -n "$debug_target_pid" && "$debug_target_pid" =~ ^[0-9]+$ && "$debug_target_pid" != "0" ]]; then
      if debug_profile_disable "$debug_target_pid" "$debug_profile_json" >/dev/null 2>&1; then
        debug_report_profile "$debug_profile_json" "$size" "$run" "$debug_target_name" "$debug_target_pid"
        log "size=$size run=$run debug_profile captured target=$debug_target_name pid=$debug_target_pid"
      else
        log "size=$size run=$run debug_profile disable_failed target=$debug_target_name pid=$debug_target_pid"
      fi
    fi
    # #endregion
    if ! agent_wait_for_routes "$expected_routes" "$out_run/agent_after_install.json" "$out_run/agent_after_install.txt" "$ROUTE_SYNC_TIMEOUT"; then
      log "size=$size run=$run agent_after_install mismatch expected_routes=$expected_routes"
      exit 1
    fi
    log "size=$size run=$run agent_after_install routes=$expected_routes"
    if ! agent_wait_for_install_window "$install_expected_count" "$out_run/install_window.json" "$out_run/install_window.txt" "$ROUTE_SYNC_TIMEOUT"; then
      log "size=$size run=$run install_window mismatch expected_count=$install_expected_count"
      exit 1
    fi
    IFS=',' read -r install_count install_window_ms install_idle_ms install_done < <(
      python3 - "$out_run/install_window.json" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
print(
    f"{int(data.get('count', 0) or 0)},"
    f"{int(data.get('window_ms', 0) or 0)},"
    f"{int(data.get('idle_ms', 0) or 0)},"
    f"{1 if data.get('done') else 0}"
)
PY
    )
    log "size=$size run=$run install_window count=$install_count window_ms=$install_window_ms idle_ms=$install_idle_ms done=$install_done"

    run_remove "$out_run"
    if ! agent_wait_for_routes "$agent_routes_before" "$out_run/agent_after_remove.json" "$out_run/agent_after_remove.txt" "$ROUTE_SYNC_TIMEOUT"; then
      log "size=$size run=$run post_remove mismatch expected_routes=$agent_routes_before"
      append_run "$size" "$run" "$gate_ok" "$repair_count" "$out_run"
      exit 1
    fi

    if ! wait_for_global_prefix_absent "$out_run/global_after_remove.csv" "$out_run/global_after_remove.txt" "$ROUTE_SYNC_TIMEOUT"; then
      global_bad_after=$(awk -F= '/^bad=/{print $2}' "$out_run/global_after_remove.txt" | tail -n1)
      global_matched_after=$(awk -F= '/^matched_total=/{print $2}' "$out_run/global_after_remove.txt" | tail -n1)
      log "size=$size run=$run global_post_remove_ok=0 bad=${global_bad_after:-unknown} matched_total=${global_matched_after:-unknown}"
      append_run "$size" "$run" "$gate_ok" "$repair_count" "$out_run"
      exit 1
    fi
    log "size=$size run=$run global_post_remove_ok=1"

    append_run "$size" "$run" "$gate_ok" "$repair_count" "$out_run"
    log "size=$size run=$run complete"
  done

  append_stats "$size" "$build_mode" "$build_seconds" "$built_containers"
  log "size=$size stats appended"
  prev=$size
done

log "ROOT=$ROOT"
log "STAT_CSV=$STAT_CSV"
cat "$STAT_CSV"
