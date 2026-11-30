#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAPER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PAPER_DIR}/.." && pwd)"
FIG_DIR="${PAPER_DIR}/fibypass-paper/figures"

BENCH_SCRIPT="${REPO_ROOT}/scripts/measurements/run_netlink_cross_netns_listener_bench.sh"

RUN_ROOT="/tmp/kernel_socket1_scale_sweep_repeat10_$(date +%Y%m%d_%H%M%S)"
SUMMARY_CSV="${FIG_DIR}/kernel_socket1_scale_sweep_repeat10_summary.csv"
PLOT_RAW_CSV="${FIG_DIR}/kernel_socket1_scale_sweep_repeat10_raw.csv"
REPEATS=10
CORES_CSV="1,2,4,8,16"
ROUTES_PER_CORE=125000
INJECT_AFFINITY="18-35"
VERIFY_TIMEOUT_SEC=1
FIB_IDLE_MS=1000
FIB_MAX_SEC=1800
LISTENERS=0
BATCH=1

usage() {
  cat <<'EOF'
用法:
  sudo ./paper/scalability/run_kernel_socket1_scale_sweep_repeat10.sh [选项]
  sudo ./paper/scalability/run_kernel_socket1_scale_sweep_repeat10.sh --check

默认行为:
  - 在 socket1 CPU 集上运行 kernel route install 多核扩展实验
  - 核数默认为 1/2/4/8/16
  - 每个核数重复 10 次
  - 每核注入 125000 条 route，总数随核数线性增加
  - 输出运行原始数据到 /tmp/kernel_socket1_scale_sweep_repeat10_<timestamp>/
  - 输出论文绘图 CSV 到 paper/fibypass-paper/figures/

选项:
  --repeats N           重复次数，默认 10
  --cores LIST          核数组，逗号分隔，默认 1,2,4,8,16
  --routes-per-core N   每核注入 route 数，默认 125000
  --inject-affinity S   injector 绑核列表，默认 18-35
  --run-root PATH       原始运行输出目录
  --summary-csv PATH    绘图汇总 CSV 输出路径
  --raw-csv PATH        绘图原始 CSV 输出路径
  --check               仅检查运行条件
  -h, --help            显示帮助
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
  check_command python3
  check_command bpftrace
  check_command ip
  check_command make
  [[ -x "${BENCH_SCRIPT}" ]] || {
    echo "未找到 bench 脚本: ${BENCH_SCRIPT}" >&2
    exit 2
  }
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
  local affinity_count
  affinity_count="$(python3 - "${INJECT_AFFINITY}" <<'PY'
import sys

raw = sys.argv[1]
cpus = []
for part in raw.split(','):
    part = part.strip()
    if not part:
        continue
    if '-' in part:
        start, end = part.split('-', 1)
        cpus.extend(range(int(start), int(end) + 1))
    else:
        cpus.append(int(part))
print(len(cpus))
PY
)"
  if (( affinity_count < max_cores )); then
    echo "inject affinity CPU 数不足: 需要 ${max_cores}，实际 ${affinity_count}" >&2
    exit 3
  fi
}

write_plot_csvs() {
  python3 - "${RUN_ROOT}/raw.csv" "${SUMMARY_CSV}" "${PLOT_RAW_CSV}" <<'PY'
import csv
import math
import pathlib
import statistics
import sys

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
        std = statistics.stdev(vals) if len(vals) > 1 else 0.0
        ci95 = 1.96 * std / math.sqrt(len(vals)) if len(vals) > 1 else 0.0
        writer.writerow([
            "kernel_socket1",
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
        install_rps = float(row["install_rps"])
        writer.writerow([
            "kernel_socket1",
            row["repeat"],
            row["cores"],
            row["install_count"],
            row["install_window_ms"],
            f"{install_rps:.3f}",
            f"{install_rps / 1e6:.6f}",
            row["out_dir"],
        ])
print(f"summary_csv={summary_csv}")
print(f"plot_raw_csv={plot_raw_csv}")
PY
}

run_experiments() {
  local raw_csv
  raw_csv="${RUN_ROOT}/raw.csv"
  mkdir -p "${RUN_ROOT}" "${FIG_DIR}"
  printf 'repeat,cores,install_count,install_window_ms,install_rps,out_dir\n' >"${raw_csv}"

  local repeat cores total_routes out_dir
  local -a core_items
  IFS=',' read -r -a core_items <<<"${CORES_CSV}"

  for repeat in $(seq 1 "${REPEATS}"); do
    for cores in "${core_items[@]}"; do
      cores="${cores// /}"
      [[ -z "${cores}" ]] && continue
      total_routes=$((cores * ROUTES_PER_CORE))
      out_dir="${RUN_ROOT}/repeat_${repeat}/${cores}c"
      mkdir -p "${out_dir}"
      LISTENERS="${LISTENERS}" \
      COUNT="${total_routes}" \
      THREADS="${cores}" \
      BATCH="${BATCH}" \
      VERIFY_TIMEOUT_SEC="${VERIFY_TIMEOUT_SEC}" \
      FIB_PROBE=1 \
      FIB_PROTO=static \
      FIB_IDLE_MS="${FIB_IDLE_MS}" \
      FIB_MAX_SEC="${FIB_MAX_SEC}" \
      INJECT_AFFINITY="${INJECT_AFFINITY}" \
      "${BENCH_SCRIPT}" "${out_dir}"
      python3 - "${repeat}" "${cores}" "${out_dir}" "${raw_csv}" <<'PY'
import csv
import pathlib
import sys

repeat = int(sys.argv[1])
cores = int(sys.argv[2])
out_dir = pathlib.Path(sys.argv[3])
raw_csv = pathlib.Path(sys.argv[4])

meta = {}
with open(out_dir / "meta.csv", "r", encoding="utf-8", newline="") as fh:
    reader = csv.reader(fh)
    header = next(reader)
    if header != ["key", "value"]:
        raise SystemExit(f"unexpected meta header: {header}")
    for row in reader:
        if len(row) == 2:
            meta[row[0]] = row[1]

install_count = int(meta.get("fib_routes") or meta.get("routes_sent") or 0)
install_window_ms = float(meta.get("fib_window_ms") or 0.0)
install_rps = float(meta.get("fib_rps") or 0.0)
row = [
    str(repeat),
    str(cores),
    str(install_count),
    f"{install_window_ms:.3f}",
    f"{install_rps:.3f}",
    str(out_dir),
]
with open(raw_csv, "a", encoding="utf-8", newline="") as fh:
    csv.writer(fh).writerow(row)
print(",".join(row), flush=True)
PY
    done
  done
}

do_check() {
  check_environment
  echo "bench_script: ${BENCH_SCRIPT}"
  echo "fig_dir: ${FIG_DIR}"
  echo "inject_affinity: ${INJECT_AFFINITY}"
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
    --routes-per-core)
      ROUTES_PER_CORE="$2"
      shift 2
      ;;
    --inject-affinity)
      INJECT_AFFINITY="$2"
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

for v in REPEATS ROUTES_PER_CORE; do
  if ! [[ "${!v}" =~ ^[0-9]+$ ]] || [[ "${!v}" -le 0 ]]; then
    echo "非法参数 ${v}=${!v}" >&2
    exit 3
  fi
done

check_environment
run_experiments
write_plot_csvs

echo "[DONE] run_root=${RUN_ROOT}"
echo "[DONE] summary_csv=${SUMMARY_CSV}"
echo "[DONE] raw_csv=${PLOT_RAW_CSV}"
