#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'USAGE'
用法:
  sudo ./precheck_faultadj_flowset.sh META_ENV [OUT_CSV]

说明:
  - 兼容入口，实际预检逻辑由 `ospf_measurement_controller.py` 执行
  - 仅做一次性连通性和出接口检查
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || $# -lt 1 ]]; then
  usage
  exit $([[ $# -lt 1 ]] && echo 2 || echo 0)
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONTROLLER="$SCRIPT_DIR/ospf_measurement_controller.py"
MESH_PRECHECK="$SCRIPT_DIR/mesh_precheck.py"
META_ENV="$1"
OUT_CSV="${2:-$(dirname "$META_ENV")/faultadj_precheck.csv}"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }
[[ -f "$META_ENV" ]] || { echo "缺少 meta.env: $META_ENV" >&2; exit 2; }

if grep -q '^topology_mode=mesh$' "$META_ENV"; then
  [[ -f "$MESH_PRECHECK" ]] || { echo "缺少控制器: $MESH_PRECHECK" >&2; exit 2; }
  exec python3 "$MESH_PRECHECK" \
    --meta-env "$META_ENV" \
    --flowset-mode "${FLOWSET_MODE:-fault_adjacent}" \
    --out-csv "$OUT_CSV"
fi

[[ -f "$CONTROLLER" ]] || { echo "缺少控制器: $CONTROLLER" >&2; exit 2; }
exec python3 "$CONTROLLER" precheck \
  --meta-env "$META_ENV" \
  --flowset-mode "${FLOWSET_MODE:-fault_adjacent}" \
  --out-csv "$OUT_CSV"
