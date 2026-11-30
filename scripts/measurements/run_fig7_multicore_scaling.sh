#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  sudo ./run_fig7_multicore_scaling.sh [options]

Options:
  --root PATH              Output directory root (default: /tmp/fig7_multicore_scaling_<ts>)
  --systems LIST           Comma-separated systems: kernel,fibypass (default: kernel,fibypass)
  --cores LIST             Comma-separated core counts (default: 1,2,4,8,16)
  --repeats N              Repeats per core count (default: 5)
  --kernel-count N         Kernel injector route count per run (default: 1000000)
  --kernel-batch N         Kernel injector batch size (default: 1)
  --fib-idle-ms N          Kernel bpftrace idle threshold (default: 1000)
  --fib-max-sec N          Kernel bpftrace max seconds (default: 1800)
  --agent-count N          FIBypass total route updates per run (default: 200000)
  --agent-warmup N         FIBypass warmup repeats before timing (default: 1)
  --agent-mode MODE        FIBypass bench mode (default: handler_direct)
  --agent-affinity SPEC    FIBypass bench affinity (e.g. auto, auto-socket, socket0)
  --agent-ebpf-ready-timeout N  FIBypass bpftrace READY timeout seconds (default: 60)
  --agent-ebpf-idle-ms N   FIBypass bpftrace idle threshold (default: 1000)
  --agent-ebpf-max-sec N   FIBypass bpftrace max duration seconds (default: 600)
  --agent-bin PATH         fpm-agent binary path (default: <repo>/bin/fpm-agent)
  --skip-build-agent       Reuse existing fpm-agent without go build
  --skip-build-injector    Reuse existing netlink-injector without make
  --keep-agent             Keep the agent process running after the sweep
  -h, --help               Show this help

Outputs:
  - summary.csv: per-run raw results for kernel and FIBypass
  - stats.csv: aggregated mean/std/sem by system and cores
  - progress.log: runner log
  - kernel/c<core>/r<k>/*: raw kernel run artifacts
  - fibypass/c<core>/r<k>/*: raw FIBypass run artifacts
EOF
  exit 0
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run as root (sudo)." >&2
  exit 1
fi

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
KERNEL_BENCH="$REPO_ROOT/scripts/measurements/run_netlink_cross_netns_listener_bench.sh"
EBPF_WINDOW_TMPL="$REPO_ROOT/scripts/measurements/baseline_ebpf_window.bt.tmpl"
AGENT_BIN="$REPO_ROOT/bin/fpm-agent"
NETLINK_INJ_MAKE_DIR="$REPO_ROOT/tools/netlink_injector"

ROOT="/tmp/fig7_multicore_scaling_$(date +%Y%m%d_%H%M%S)"
SYSTEM_LIST="kernel,fibypass"
CORE_LIST="1,2,4,8,16"
REPEATS=5
KERNEL_COUNT=1000000
KERNEL_BATCH=1
FIB_IDLE_MS=1000
FIB_MAX_SEC=1800
AGENT_COUNT=200000
AGENT_WARMUP=1
AGENT_MODE="handler_direct"
AGENT_AFFINITY=""
AGENT_EBPF_READY_TIMEOUT=60
AGENT_EBPF_IDLE_MS=1000
AGENT_EBPF_MAX_SEC=600
BUILD_AGENT=1
BUILD_INJECTOR=1
KEEP_AGENT=0
AGENT_MAX_PER_SHARD=200000
AGENT_EBPF_PROBE_PID=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=$2; shift 2 ;;
    --systems) SYSTEM_LIST=$2; shift 2 ;;
    --cores) CORE_LIST=$2; shift 2 ;;
    --repeats) REPEATS=$2; shift 2 ;;
    --kernel-count) KERNEL_COUNT=$2; shift 2 ;;
    --kernel-batch) KERNEL_BATCH=$2; shift 2 ;;
    --fib-idle-ms) FIB_IDLE_MS=$2; shift 2 ;;
    --fib-max-sec) FIB_MAX_SEC=$2; shift 2 ;;
    --agent-count) AGENT_COUNT=$2; shift 2 ;;
    --agent-warmup) AGENT_WARMUP=$2; shift 2 ;;
    --agent-mode) AGENT_MODE=$2; shift 2 ;;
    --agent-affinity) AGENT_AFFINITY=$2; shift 2 ;;
    --agent-ebpf-ready-timeout) AGENT_EBPF_READY_TIMEOUT=$2; shift 2 ;;
    --agent-ebpf-idle-ms) AGENT_EBPF_IDLE_MS=$2; shift 2 ;;
    --agent-ebpf-max-sec) AGENT_EBPF_MAX_SEC=$2; shift 2 ;;
    --agent-bin) AGENT_BIN=$2; shift 2 ;;
    --skip-build-agent) BUILD_AGENT=0; shift ;;
    --skip-build-injector) BUILD_INJECTOR=0; shift ;;
    --keep-agent) KEEP_AGENT=1; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

[[ ${ROOT:0:1} == "/" ]] || { echo "--root must be absolute path" >&2; exit 1; }
[[ ${AGENT_BIN:0:1} == "/" ]] || { echo "--agent-bin must be absolute path" >&2; exit 1; }
for v in REPEATS KERNEL_COUNT KERNEL_BATCH FIB_IDLE_MS FIB_MAX_SEC AGENT_COUNT AGENT_WARMUP AGENT_EBPF_READY_TIMEOUT AGENT_EBPF_IDLE_MS AGENT_EBPF_MAX_SEC; do
  [[ "${!v}" =~ ^[0-9]+$ ]] || { echo "--${v,,} must be integer" >&2; exit 1; }
done
case "$AGENT_MODE" in
  handler|handler_reuse|handler_ptr|handler_direct|prepared|raw|rawsyscall) ;;
  *) echo "--agent-mode invalid: $AGENT_MODE" >&2; exit 1 ;;
esac

IFS=',' read -r -a CORES <<<"$CORE_LIST"
[[ ${#CORES[@]} -gt 0 ]] || { echo "No cores provided" >&2; exit 1; }
RUN_KERNEL=0
RUN_FIBYPASS=0
IFS=',' read -r -a SYSTEMS <<<"$SYSTEM_LIST"
for system in "${SYSTEMS[@]}"; do
  case "$system" in
    kernel) RUN_KERNEL=1 ;;
    fibypass) RUN_FIBYPASS=1 ;;
    *) echo "Invalid system: $system" >&2; exit 1 ;;
  esac
done
if (( ! RUN_KERNEL && ! RUN_FIBYPASS )); then
  echo "No systems selected" >&2
  exit 1
fi
for core in "${CORES[@]}"; do
  [[ "$core" =~ ^[0-9]+$ ]] || { echo "Invalid core count: $core" >&2; exit 1; }
  count_per_shard=$(( (AGENT_COUNT + core - 1) / core ))
  if (( count_per_shard > AGENT_MAX_PER_SHARD )); then
    echo "FIBypass count per shard exceeds inner-map capacity: total=${AGENT_COUNT} cores=${core} per_shard=${count_per_shard} max=${AGENT_MAX_PER_SHARD}" >&2
    exit 1
  fi
done

mkdir -p "$ROOT/kernel" "$ROOT/fibypass"
LOG="$ROOT/progress.log"
SUMMARY_CSV="$ROOT/summary.csv"
STATS_CSV="$ROOT/stats.csv"
AGENT_LOG="${AGENT_LOG:-/dev/null}"
AGENT_PID=""
AGENT_CURRENT_CORE=""
RESTORE_UID="${SUDO_UID:-}"
RESTORE_GID="${SUDO_GID:-}"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"
}

cleanup() {
  if [[ -n "${AGENT_EBPF_PROBE_PID:-}" ]]; then
    kill "$AGENT_EBPF_PROBE_PID" >/dev/null 2>&1 || true
    wait "$AGENT_EBPF_PROBE_PID" 2>/dev/null || true
  fi
  if [[ -n "${AGENT_PID:-}" && "$KEEP_AGENT" != "1" ]]; then
    kill "$AGENT_PID" >/dev/null 2>&1 || true
    wait "$AGENT_PID" 2>/dev/null || true
  fi
  if [[ -n "${RESTORE_UID:-}" && -n "${RESTORE_GID:-}" ]]; then
    chown -R "${RESTORE_UID}:${RESTORE_GID}" "$ROOT" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing command: $1" >&2
    exit 1
  }
}

need_cmd python3
need_cmd curl
if (( RUN_KERNEL )); then
  need_cmd make
  need_cmd bpftrace
fi
if (( RUN_FIBYPASS )); then
  need_cmd bpftrace
  [[ -f "$EBPF_WINDOW_TMPL" ]] || { echo "ebpf window template not found: $EBPF_WINDOW_TMPL" >&2; exit 1; }
fi
if (( RUN_FIBYPASS && BUILD_AGENT )); then
  need_cmd go
fi

ensure_binaries() {
  if (( RUN_KERNEL && BUILD_INJECTOR )); then
    log "build netlink-injector"
    make -C "$NETLINK_INJ_MAKE_DIR" build >/dev/null
  fi
  if (( RUN_FIBYPASS && BUILD_AGENT )); then
    log "build fpm-agent"
    (cd "$REPO_ROOT" && go build -o "$AGENT_BIN" ./cmd/agent) >/dev/null
  fi
  if (( RUN_FIBYPASS )); then
    [[ -x "$AGENT_BIN" ]] || { echo "agent binary not found: $AGENT_BIN" >&2; exit 1; }
  fi
}

wait_http_ready() {
  local url=$1
  local timeout_sec=$2
  local deadline=$((SECONDS + timeout_sec))
  while (( SECONDS < deadline )); do
    if curl -fsS "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

start_agent() {
  local gomaxprocs=$1
  local force_restart=${2:-0}
  if [[ "$force_restart" != "1" ]] && [[ -n "${AGENT_PID:-}" ]] && kill -0 "$AGENT_PID" >/dev/null 2>&1 && [[ "${AGENT_CURRENT_CORE:-}" == "$gomaxprocs" ]]; then
    return 0
  fi
  if [[ -n "${AGENT_PID:-}" ]] && kill -0 "$AGENT_PID" >/dev/null 2>&1; then
    log "restart fpm-agent test-mode gomaxprocs=$gomaxprocs"
    kill "$AGENT_PID" >/dev/null 2>&1 || true
    wait "$AGENT_PID" 2>/dev/null || true
  else
    log "start fpm-agent test-mode gomaxprocs=$gomaxprocs"
  fi
  FPM_AGENT_TEST_MODE=1 \
  FPM_AGENT_INSTALL_WINDOW=1 \
  FPM_AGENT_INSTALL_WINDOW_IDLE_MS=1000 \
  FPM_AGENT_GOMAXPROCS="$gomaxprocs" \
  "$AGENT_BIN" >"$AGENT_LOG" 2>&1 &
  AGENT_PID=$!
  AGENT_CURRENT_CORE="$gomaxprocs"
  if ! wait_http_ready "http://127.0.0.1:2621/admin/install_window" 30; then
    echo "fpm-agent admin server did not become ready" >&2
    exit 1
  fi
}

reset_fibypass_state() {
  local out_dir=$1
  local phase=$2
  curl -fsS "http://127.0.0.1:2621/admin/bench/reset_router?recreate=true" >"$out_dir/${phase}_reset_router.json"
  curl -fsS -X POST "http://127.0.0.1:2621/admin/fpm/workers/reset" >"$out_dir/${phase}_workers_reset.json"
  curl -fsS -X POST "http://127.0.0.1:2621/admin/install_window/reset" >"$out_dir/${phase}_install_window_reset.txt"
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

start_agent_ebpf_probe() {
  local out_dir=$1
  local bt_file="$out_dir/ebpf_window.bt"
  local raw_file="$out_dir/ebpf_window.raw"
  local err_file="$out_dir/ebpf_window.err"
  local target_cond
  target_cond=$(build_ebpf_target_cond "${AGENT_PID}")
  sed \
    -e "s/{{TARGET_COND}}/${target_cond}/g" \
    -e "s/{{IDLE_MS}}/${AGENT_EBPF_IDLE_MS}/g" \
    -e "s/{{MAX_SEC}}/${AGENT_EBPF_MAX_SEC}/g" \
    "$EBPF_WINDOW_TMPL" >"$bt_file"
  printf 'target=%s\n' "$AGENT_PID" >"$out_dir/ebpf_probe.txt"
  bpftrace -q "$bt_file" >"$raw_file" 2>"$err_file" &
  AGENT_EBPF_PROBE_PID=$!
  local i
  for i in $(seq 1 "$AGENT_EBPF_READY_TIMEOUT"); do
    if grep -q "READY" "$raw_file" 2>/dev/null; then
      return 0
    fi
    if ! kill -0 "$AGENT_EBPF_PROBE_PID" 2>/dev/null; then
      echo "agent ebpf probe exited prematurely, see $err_file" >&2
      AGENT_EBPF_PROBE_PID=""
      return 1
    fi
    sleep 1
  done
  echo "agent ebpf probe did not become READY within ${AGENT_EBPF_READY_TIMEOUT}s" >&2
  kill "$AGENT_EBPF_PROBE_PID" 2>/dev/null || true
  wait "$AGENT_EBPF_PROBE_PID" 2>/dev/null || true
  AGENT_EBPF_PROBE_PID=""
  return 1
}

finish_agent_ebpf_probe() {
  local out_dir=$1
  local deadline=$((SECONDS + AGENT_EBPF_MAX_SEC + 10))
  if [[ -z "${AGENT_EBPF_PROBE_PID:-}" ]]; then
    return 0
  fi
  while kill -0 "$AGENT_EBPF_PROBE_PID" 2>/dev/null; do
    if (( SECONDS > deadline )); then
      echo "agent ebpf probe timeout, killing" >&2
      kill "$AGENT_EBPF_PROBE_PID" 2>/dev/null || true
      break
    fi
    sleep 1
  done
  wait "$AGENT_EBPF_PROBE_PID" 2>/dev/null || true
  AGENT_EBPF_PROBE_PID=""
  python3 - "$out_dir/ebpf_window.raw" "$out_dir/ebpf_window.csv" <<'PY'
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
with open(csv_path, "w", encoding="utf-8") as f:
    f.write("ebpf_ops,ebpf_window_ms,ebpf_window_s,ebpf_rps\n")
    if parsed:
        ops, window_ms = parsed
        window_s = window_ms / 1000.0
        rps = ops / window_s if window_s > 0 else 0.0
        f.write(f"{ops},{window_ms},{window_s:.6f},{rps:.2f}\n")
    else:
        f.write("0,0,0.000000,0.00\n")
        print(f"WARNING: no FINAL line in {raw_path}", file=sys.stderr)
PY
}

run_kernel_case() {
  local core=$1
  local repeat=$2
  local out_dir="$ROOT/kernel/c${core}/r$(printf '%02d' "$repeat")"
  mkdir -p "$out_dir"
  log "kernel start cores=$core repeat=$repeat"
  FIB_PROBE=1 \
  FIB_PROTO=static \
  FIB_IDLE_MS="$FIB_IDLE_MS" \
  FIB_MAX_SEC="$FIB_MAX_SEC" \
  LISTENERS=0 \
  COUNT="$KERNEL_COUNT" \
  THREADS="$core" \
  BATCH="$KERNEL_BATCH" \
  VERIFY_TIMEOUT_SEC=1 \
  "$KERNEL_BENCH" "$out_dir"

  python3 - "$out_dir/meta.csv" "$SUMMARY_CSV" "$core" "$repeat" <<'PY'
import csv
import sys

meta_path, summary_path, core, repeat = sys.argv[1:]
data = {}
with open(meta_path, "r", encoding="utf-8", newline="") as fh:
    reader = csv.reader(fh)
    header = next(reader)
    if header != ["key", "value"]:
        raise SystemExit(f"unexpected meta header: {header}")
    for row in reader:
        if len(row) == 2:
            data[row[0]] = row[1]

fib_rps = float(data["fib_rps"])
window_s = float(data["fib_window_s"])
elapsed_s = float(data["elapsed_s"])
route_count = int(data.get("routes_sent", data.get("count", "0")))
with open(summary_path, "a", encoding="utf-8", newline="") as fh:
    csv.writer(fh).writerow([
        "kernel",
        core,
        repeat,
        route_count,
        data.get("threads", core),
        data.get("batch", ""),
        route_count,
        f"{window_s:.6f}",
        f"{fib_rps:.6f}",
        f"{elapsed_s:.6f}",
        f"{(route_count / elapsed_s) if elapsed_s > 0 else 0.0:.6f}",
        "",
        "",
        route_count,
        f"{window_s:.6f}",
        f"{fib_rps:.6f}",
        meta_path.rsplit("/", 1)[0],
    ])
PY
  log "kernel done cores=$core repeat=$repeat"
}

run_fibypass_case() {
  local core=$1
  local repeat=$2
  local out_dir="$ROOT/fibypass/c${core}/r$(printf '%02d' "$repeat")"
  local bench_json="$out_dir/bench.json"
  local install_json="$out_dir/install_window.json"
  local count_per_shard=$(( (AGENT_COUNT + core - 1) / core ))
  local warmup_idx=""
  local bench_url_base="http://127.0.0.1:2621/admin/bench/sharded_inplace_update?mode=${AGENT_MODE}&shards=${core}&count=${count_per_shard}&repeat=1&warmup_repeat=0"
  mkdir -p "$out_dir"
  log "fibypass start cores=$core repeat=$repeat total_ops_target=$AGENT_COUNT count_per_shard=$count_per_shard"

  start_agent "$core" 1
  reset_fibypass_state "$out_dir" "prewarm"

  for warmup_idx in $(seq 1 "$AGENT_WARMUP"); do
    local warmup_url="$bench_url_base"
    if [[ -n "$AGENT_AFFINITY" ]]; then
      warmup_url="${warmup_url}&affinity=${AGENT_AFFINITY}"
    fi
    curl -fsS \
      "$warmup_url" \
      >"$out_dir/warmup_${warmup_idx}.json"
  done

  reset_fibypass_state "$out_dir" "measure"
  start_agent_ebpf_probe "$out_dir"
  local bench_url="$bench_url_base"
  if [[ -n "$AGENT_AFFINITY" ]]; then
    bench_url="${bench_url}&affinity=${AGENT_AFFINITY}"
  fi
  curl -fsS \
    "$bench_url" \
    >"$bench_json"
  finish_agent_ebpf_probe "$out_dir"
  curl -fsS "http://127.0.0.1:2621/admin/install_window" >"$install_json"

  python3 - "$bench_json" "$install_json" "$out_dir/ebpf_window.csv" "$SUMMARY_CSV" "$core" "$repeat" "$out_dir" <<'PY'
import csv
import json
import sys

bench_path, install_path, ebpf_path, summary_path, core, repeat, out_dir = sys.argv[1:]
bench = json.load(open(bench_path, "r", encoding="utf-8"))
install = json.load(open(install_path, "r", encoding="utf-8"))
with open(ebpf_path, "r", encoding="utf-8", newline="") as fh:
    ebpf = next(csv.DictReader(fh))

total_ops = int(bench.get("total_ops", 0))
wall_ms = float(bench.get("ms", 0.0))
wall_s = wall_ms / 1000.0 if wall_ms > 0 else 0.0
wall_rps = (total_ops / wall_s) if wall_s > 0 else 0.0
install_count = int(install.get("count", 0))
install_window_ms = float(install.get("window_ms", 0.0))
install_window_s = install_window_ms / 1000.0 if install_window_ms > 0 else 0.0
install_rps = (install_count / install_window_s) if install_window_s > 0 else 0.0
ebpf_count = int(ebpf.get("ebpf_ops", 0))
ebpf_window_s = float(ebpf.get("ebpf_window_s", 0.0))
ebpf_rps = float(ebpf.get("ebpf_rps", 0.0))

with open(summary_path, "a", encoding="utf-8", newline="") as fh:
    csv.writer(fh).writerow([
        "fibypass",
        core,
        repeat,
        total_ops,
        bench.get("shards", core),
        "",
        install_count,
        f"{install_window_s:.6f}",
        f"{install_rps:.6f}",
        f"{wall_s:.6f}",
        f"{wall_rps:.6f}",
        bench.get("processed_delta", ""),
        bench.get("mode", ""),
        ebpf_count,
        f"{ebpf_window_s:.6f}",
        f"{ebpf_rps:.6f}",
        out_dir,
    ])
PY
  log "fibypass done cores=$core repeat=$repeat"
}

write_stats() {
  python3 - "$SUMMARY_CSV" "$STATS_CSV" <<'PY'
import csv
import statistics
import sys
from collections import defaultdict

summary_path, stats_path = sys.argv[1:]
rows = list(csv.DictReader(open(summary_path, "r", encoding="utf-8", newline="")))
groups = defaultdict(list)
for row in rows:
    groups[(row["system"], int(row["cores"]))].append(row)

with open(stats_path, "w", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow([
        "system",
        "cores",
        "repeats",
        "metric",
        "mean",
        "std",
        "sem",
        "min",
        "max",
    ])
    for system, cores in sorted(groups):
        group = groups[(system, cores)]
        for metric in ("install_rps", "wall_rps", "ebpf_rps"):
            vals = [float(row[metric]) for row in group if row[metric] != ""]
            if not vals:
                continue
            std = statistics.stdev(vals) if len(vals) > 1 else 0.0
            sem = std / (len(vals) ** 0.5) if len(vals) > 1 else 0.0
            writer.writerow([
                system,
                cores,
                len(vals),
                metric,
                f"{statistics.mean(vals):.6f}",
                f"{std:.6f}",
                f"{sem:.6f}",
                f"{min(vals):.6f}",
                f"{max(vals):.6f}",
            ])
PY
}

printf '%s\n' 'system,cores,repeat,total_ops,workers,batch,install_count,install_window_s,install_rps,wall_s,wall_rps,processed_delta,mode,ebpf_count,ebpf_window_s,ebpf_rps,out_dir' >"$SUMMARY_CSV"

ensure_binaries
for core in "${CORES[@]}"; do
  for repeat in $(seq 1 "$REPEATS"); do
    if (( RUN_KERNEL )); then
      run_kernel_case "$core" "$repeat"
    fi
    if (( RUN_FIBYPASS )); then
      run_fibypass_case "$core" "$repeat"
    fi
  done
done

write_stats
log "fig7 multicore sweep complete root=$ROOT"
