#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
用法:
  sudo ./run_ospf_representative_flowset.sh OUT_DIR META_ENV

说明:
  - UDP 版 kernel stale-window 重复测量入口
  - 保留 `OUT_DIR META_ENV` 接口，内部使用共享 UDP canary harness
  - 输出目录内会产出 `all_repeats_per_flow.csv` 与 `flow_stability_summary.csv`
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONTROLLER="$SCRIPT_DIR/ospf_udp_measurement.py"

OUT_DIR="${1:-/tmp/ospf_representative_flowset}"
META_ENV_PATH="${2:-/tmp/ospf_scale500_preserve2/scale_0500/run_005/meta.env}"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }
[[ -f "$CONTROLLER" ]] || { echo "缺少控制器: $CONTROLLER" >&2; exit 2; }
[[ -f "$META_ENV_PATH" ]] || { echo "缺少 meta.env: $META_ENV_PATH" >&2; exit 2; }

exec python3 "$CONTROLLER" measure \
  --out-dir "$OUT_DIR" \
  --meta-env "$META_ENV_PATH" \
  --flowset-mode "${FLOWSET_MODE:-fault_edge_only}" \
  --repeats "${REPEATS:-5}"
