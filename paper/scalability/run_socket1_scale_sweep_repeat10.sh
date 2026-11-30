#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAPER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PAPER_DIR}/.." && pwd)"
FIG_DIR="${PAPER_DIR}/fibypass-paper/figures"

RUN_ROOT="/tmp/socket1_scale_sweep_repeat10_$(date +%Y%m%d_%H%M%S)"
SUMMARY_CSV="${FIG_DIR}/socket1_scale_sweep_repeat10_summary.csv"
PLOT_RAW_CSV="${FIG_DIR}/socket1_scale_sweep_repeat10_raw.csv"
REPEATS=10
CORES_CSV="1,2,4,8,16"
BUILD_AGENT=0
DISABLE_DEBUG_ENVS=1

AGENT_BIN="${REPO_ROOT}/bin/fpm-agent"
SENDER_BIN="${REPO_ROOT}/bin/fpm-sender"
DOCKER_NETWORK="frr-mgmt-tailaff32"
DOCKER_LABEL="fpm=tailaff32"
NAME_REGEX='^tailaff32-S1_'
TASKSET_CPU="18-35"
AFFINITY="socket1"
ROUTES_PER_TARGET=125000
TARGET_HOST="10.251.0.1"
TARGET_PORT=2620
TARGET_GATEWAY="10.251.0.1"
TARGET_OIF=2
TARGET_BATCH=256
TARGET_BARRIER_NS=$((20 * 1000 * 1000 * 1000))

AGENT_PID=""
declare -a DISABLED_DEBUG_ENVS=()
declare -a DISABLED_DEBUG_ENVS_BAK=()

usage() {
  cat <<'EOF'
用法:
  sudo ./paper/scalability/run_socket1_scale_sweep_repeat10.sh [选项]
  sudo ./paper/scalability/run_socket1_scale_sweep_repeat10.sh --check

默认行为:
  - 在 socket1 上运行 1/2/4/8/16 核扩展实验
  - 每个核数重复 10 次
  - 默认临时屏蔽 .dbg/raw-syscall-tail.env 与 .dbg/remaining-scaling-tail.env，
    保持无插桩口径
  - 输出运行原始数据到 /tmp/socket1_scale_sweep_repeat10_<timestamp>/
  - 输出论文绘图 CSV 到 paper/fibypass-paper/figures/

选项:
  --repeats N           重复次数，默认 10
  --cores LIST          核数组，逗号分隔，默认 1,2,4,8,16
  --run-root PATH       原始运行输出目录
  --summary-csv PATH    绘图汇总 CSV 输出路径
  --raw-csv PATH        绘图原始 CSV 输出路径
  --build-agent         运行前重新构建 bin/fpm-agent
  --keep-debug-env      不临时屏蔽 .dbg 调试 env
  --check               仅检查运行条件
  -h, --help            显示帮助

示例:
  sudo ./paper/scalability/run_socket1_scale_sweep_repeat10.sh
  sudo ./paper/scalability/run_socket1_scale_sweep_repeat10.sh --repeats 5 --cores 1,2,4,8,16
EOF
}

check_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "需要 root 权限运行：sudo $0 ..." >&2
    exit 1
  fi
}

check_command() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "缺少命令: $cmd" >&2
    exit 2
  fi
}

check_environment() {
  check_root
  check_command docker
  check_command curl
  check_command nsenter
  check_command python3
  check_command taskset
  if [[ ! -x "${AGENT_BIN}" ]]; then
    echo "未找到可执行 agent 二进制: ${AGENT_BIN}" >&2
    exit 2
  fi
  if [[ ! -x "${SENDER_BIN}" ]]; then
    echo "未找到可执行 sender 二进制: ${SENDER_BIN}" >&2
    exit 2
  fi
  local max_cores=0
  IFS=',' read -r -a core_items <<<"${CORES_CSV}"
  for item in "${core_items[@]}"; do
    item="${item// /}"
    [[ -z "${item}" ]] && continue
    if ! [[ "${item}" =~ ^[0-9]+$ ]] || [[ "${item}" -le 0 ]]; then
      echo "非法 cores 配置: ${item}" >&2
      exit 3
    fi
    if (( item > max_cores )); then
      max_cores="${item}"
    fi
  done
  local container_count
  container_count="$(docker ps --format '{{.Names}}' | grep -E "${NAME_REGEX}" | wc -l)"
  if (( container_count < max_cores )); then
    echo "tailaff32-S1_ 容器数量不足: 需要 ${max_cores}，实际 ${container_count}" >&2
    exit 4
  fi
}

disable_debug_env_if_present() {
  local path="$1"
  local backup="$2"
  if [[ -f "${path}" ]]; then
    mv "${path}" "${backup}"
    DISABLED_DEBUG_ENVS+=("${path}")
    DISABLED_DEBUG_ENVS_BAK+=("${backup}")
  fi
}

disable_debug_envs() {
  if [[ "${DISABLE_DEBUG_ENVS}" -eq 0 ]]; then
    return
  fi
  disable_debug_env_if_present \
    "${REPO_ROOT}/.dbg/raw-syscall-tail.env" \
    "${REPO_ROOT}/.dbg/raw-syscall-tail.env.paperbak.$$"
  disable_debug_env_if_present \
    "${REPO_ROOT}/.dbg/remaining-scaling-tail.env" \
    "${REPO_ROOT}/.dbg/remaining-scaling-tail.env.paperbak.$$"
}

restore_debug_envs() {
  local i
  for (( i=${#DISABLED_DEBUG_ENVS[@]}-1; i>=0; i-- )); do
    if [[ -f "${DISABLED_DEBUG_ENVS_BAK[$i]}" ]]; then
      mv "${DISABLED_DEBUG_ENVS_BAK[$i]}" "${DISABLED_DEBUG_ENVS[$i]}"
    fi
  done
}

cleanup() {
  if [[ -n "${AGENT_PID:-}" ]] && kill -0 "${AGENT_PID}" >/dev/null 2>&1; then
    kill "${AGENT_PID}" >/dev/null 2>&1 || true
    wait "${AGENT_PID}" 2>/dev/null || true
  fi
  restore_debug_envs
}

trap cleanup EXIT

int_to_ip() {
  local value="$1"
  printf '%d.%d.%d.%d' \
    $(((value >> 24) & 255)) \
    $(((value >> 16) & 255)) \
    $(((value >> 8) & 255)) \
    $((value & 255))
}

wait_http() {
  local url timeout deadline
  url="$1"
  timeout="$2"
  deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    curl -fsS "${url}" >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

wait_install_done() {
  local out_json timeout deadline
  out_json="$1"
  timeout="$2"
  deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    if curl -fsS "http://127.0.0.1:2621/admin/install_window" >"${out_json}"; then
      if python3 - "${out_json}" <<'PY'
import json, sys
j = json.load(open(sys.argv[1], "r", encoding="utf-8"))
raise SystemExit(0 if j.get("done") and int(j.get("count", 0)) > 0 else 1)
PY
      then
        return 0
      fi
    fi
    sleep 1
  done
  return 1
}

wait_workers_idle() {
  local out_json timeout deadline
  out_json="$1"
  timeout="$2"
  deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    if curl -fsS "http://127.0.0.1:2621/admin/fpm/workers" >"${out_json}"; then
      if python3 - "${out_json}" <<'PY'
import json, sys
j = json.load(open(sys.argv[1], "r", encoding="utf-8"))
raise SystemExit(0 if int(j.get("active_connections", 0)) == 0 else 1)
PY
      then
        return 0
      fi
    fi
    sleep 1
  done
  return 1
}

write_targets() {
  local count out_file
  count="$1"
  out_file="$2"
  docker ps --format '{{.Names}}' \
    | grep -E "${NAME_REGEX}" \
    | sort -V \
    | head -n "${count}" >"${out_file}"
  [[ "$(wc -l < "${out_file}")" -eq "${count}" ]]
}

start_agent() {
  local cores out_dir
  cores="$1"
  out_dir="$2"
  pkill -f "${AGENT_BIN}" >/dev/null 2>&1 || true
  if [[ -n "${AGENT_PID:-}" ]] && kill -0 "${AGENT_PID}" >/dev/null 2>&1; then
    kill "${AGENT_PID}" >/dev/null 2>&1 || true
    wait "${AGENT_PID}" 2>/dev/null || true
  fi
  (
    cd "${REPO_ROOT}"
    taskset -c "${TASKSET_CPU}" env \
      FPM_AGENT_TEST_MODE=1 \
      FPM_AGENT_INLINE_HANDLE=1 \
      FPM_AGENT_RAW_FIB_FASTPATH=1 \
      FPM_AGENT_DISABLE_IF2RID=1 \
      FPM_AGENT_INSTALL_WINDOW=1 \
      FPM_AGENT_INSTALL_WINDOW_IDLE_MS=1000 \
      FPM_AGENT_GOMAXPROCS="${cores}" \
      FPM_AGENT_WORKER_AFFINITY="${AFFINITY}" \
      FPM_AGENT_EXECUTOR_AFFINITY="${AFFINITY}" \
      FPM_AGENT_DOCKER_NETWORK="${DOCKER_NETWORK}" \
      FPM_AGENT_DOCKER_LABEL="${DOCKER_LABEL}" \
      "${AGENT_BIN}" --executors "${cores}" >"${out_dir}/agent.log" 2>&1
  ) &
  AGENT_PID=$!
  wait_http "http://127.0.0.1:2621/admin/install_window" 30
}

build_agent_if_requested() {
  if [[ "${BUILD_AGENT}" -eq 1 ]]; then
    echo "[INFO] 构建 ${AGENT_BIN}"
    (cd "${REPO_ROOT}" && go build -o "${AGENT_BIN}" ./cmd/agent)
  fi
}

run_experiments() {
  local raw_csv
  raw_csv="${RUN_ROOT}/raw.csv"
  mkdir -p "${RUN_ROOT}" "${FIG_DIR}"
  printf 'repeat,cores,targets,install_count,install_window_ms,install_rps,out_dir\n' >"${raw_csv}"

  local repeat cores out_dir targets_file start_at_ns idx pid base_ip_int base_ip rc
  local -a core_items pids
  IFS=',' read -r -a core_items <<<"${CORES_CSV}"

  for repeat in $(seq 1 "${REPEATS}"); do
    for cores in "${core_items[@]}"; do
      cores="${cores// /}"
      [[ -z "${cores}" ]] && continue
      out_dir="${RUN_ROOT}/repeat_${repeat}/${cores}c"
      mkdir -p "${out_dir}"
      targets_file="${out_dir}/targets.txt"
      write_targets "${cores}" "${targets_file}"
      start_agent "${cores}" "${out_dir}"
      curl -fsS "http://127.0.0.1:2621/admin/bench/reset_router?recreate=true" >"${out_dir}/reset_router.json"
      curl -fsS -X POST "http://127.0.0.1:2621/admin/fpm/workers/reset" >"${out_dir}/workers_reset.json"
      curl -fsS -X POST "http://127.0.0.1:2621/admin/install_window/reset" >"${out_dir}/install_window_reset.txt"
      start_at_ns="$(python3 - <<PY
import time
print(time.monotonic_ns() + ${TARGET_BARRIER_NS})
PY
)"
      printf '%s\n' "${start_at_ns}" >"${out_dir}/start_at_ns.txt"
      idx=0
      pids=()
      while IFS= read -r container; do
        [[ -n "${container}" ]] || continue
        idx=$((idx + 1))
        base_ip_int=$((((20 << 24)) + ((idx - 1) * ROUTES_PER_TARGET)))
        base_ip="$(int_to_ip "${base_ip_int}")"
        pid="$(docker inspect --format '{{.State.Pid}}' "${container}")"
        nsenter -t "${pid}" -n -- "${SENDER_BIN}" \
          --host "${TARGET_HOST}" \
          --port "${TARGET_PORT}" \
          --connections 1 \
          --routes "${ROUTES_PER_TARGET}" \
          --batch "${TARGET_BATCH}" \
          --base-ip "${base_ip}" \
          --gateway "${TARGET_GATEWAY}" \
          --oif "${TARGET_OIF}" \
          --start-at-ns "${start_at_ns}" \
          >"${out_dir}/sender-$(printf '%02d' "${idx}").json" \
          2>"${out_dir}/sender-$(printf '%02d' "${idx}").stderr" &
        pids+=("$!")
      done <"${targets_file}"
      rc=0
      for pid in "${pids[@]}"; do
        wait "${pid}" || rc=1
      done
      [[ "${rc}" -eq 0 ]]
      wait_install_done "${out_dir}/install_window.json" 120
      wait_workers_idle "${out_dir}/workers.json" 30
      python3 - "${repeat}" "${cores}" "${out_dir}" "${raw_csv}" <<'PY'
import csv, json, pathlib, sys
repeat = int(sys.argv[1])
cores = int(sys.argv[2])
out_dir = pathlib.Path(sys.argv[3])
raw_csv = pathlib.Path(sys.argv[4])
install = json.load(open(out_dir / "install_window.json", "r", encoding="utf-8"))
count = int(install.get("count", 0))
window_ms = float(install.get("window_ms", 0.0))
rps = count / (window_ms / 1000.0) if window_ms > 0 else 0.0
row = [str(repeat), str(cores), str(cores), str(count), f"{window_ms:.3f}", f"{rps:.3f}", str(out_dir)]
with open(raw_csv, "a", encoding="utf-8", newline="") as fh:
    csv.writer(fh).writerow(row)
print(",".join(row), flush=True)
PY
    done
  done
}

write_plot_csvs() {
  python3 - "${RUN_ROOT}/raw.csv" "${SUMMARY_CSV}" "${PLOT_RAW_CSV}" <<'PY'
import csv, math, pathlib, statistics, sys
raw_csv = pathlib.Path(sys.argv[1])
summary_csv = pathlib.Path(sys.argv[2])
plot_raw_csv = pathlib.Path(sys.argv[3])
rows = list(csv.DictReader(open(raw_csv, "r", encoding="utf-8")))
by = {}
for row in rows:
    by.setdefault(int(row["cores"]), []).append(float(row["install_rps"]))
base = statistics.mean(by[1])
with open(summary_csv, "w", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow([
        "system", "cores", "runs", "mean_rps", "mean_mrps", "stddev_rps",
        "stddev_mrps", "ci95_rps", "ci95_mrps", "min_rps", "max_rps",
        "efficiency_vs_1c",
    ])
    for cores in sorted(by):
        vals = by[cores]
        mean = statistics.mean(vals)
        std = statistics.pstdev(vals) if len(vals) > 1 else 0.0
        ci95 = 1.96 * std / math.sqrt(len(vals)) if len(vals) > 1 else 0.0
        writer.writerow([
            "socket1_only",
            cores,
            len(vals),
            f"{mean:.3f}",
            f"{mean / 1e6:.6f}",
            f"{std:.3f}",
            f"{std / 1e6:.6f}",
            f"{ci95:.3f}",
            f"{ci95 / 1e6:.6f}",
            f"{min(vals):.3f}",
            f"{max(vals):.3f}",
            f"{mean / (base * cores):.6f}",
        ])
with open(plot_raw_csv, "w", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow([
        "system", "repeat", "cores", "install_count", "install_window_ms",
        "install_rps", "install_mrps", "out_dir",
    ])
    for row in rows:
        writer.writerow([
            "socket1_only",
            row["repeat"],
            row["cores"],
            row["install_count"],
            row["install_window_ms"],
            f"{float(row['install_rps']):.3f}",
            f"{float(row['install_rps']) / 1e6:.6f}",
            row["out_dir"],
        ])
print(f"summary_csv={summary_csv}")
print(f"plot_raw_csv={plot_raw_csv}")
PY
}

do_check() {
  check_environment
  echo "agent_bin: ${AGENT_BIN}"
  echo "sender_bin: ${SENDER_BIN}"
  echo "fig_dir: ${FIG_DIR}"
  echo "available_tailaff32_containers: $(docker ps --format '{{.Names}}' | grep -E "${NAME_REGEX}" | wc -l)"
  echo "check: OK"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repeats)
      REPEATS="$2"
      shift 2
      ;;
    --cores)
      CORES_CSV="$2"
      shift 2
      ;;
    --run-root)
      RUN_ROOT="$2"
      shift 2
      ;;
    --summary-csv)
      SUMMARY_CSV="$2"
      shift 2
      ;;
    --raw-csv)
      PLOT_RAW_CSV="$2"
      shift 2
      ;;
    --build-agent)
      BUILD_AGENT=1
      shift
      ;;
    --keep-debug-env)
      DISABLE_DEBUG_ENVS=0
      shift
      ;;
    --check)
      do_check
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      usage >&2
      exit 3
      ;;
  esac
done

if ! [[ "${REPEATS}" =~ ^[0-9]+$ ]] || [[ "${REPEATS}" -le 0 ]]; then
  echo "非法 repeats: ${REPEATS}" >&2
  exit 3
fi

check_environment
build_agent_if_requested
disable_debug_envs
run_experiments
write_plot_csvs

echo "[DONE] run_root=${RUN_ROOT}"
echo "[DONE] summary_csv=${SUMMARY_CSV}"
echo "[DONE] raw_csv=${PLOT_RAW_CSV}"
