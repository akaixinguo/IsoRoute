#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_ospf_fault_recovery_test.sh OUT_DIR META_ENV

说明:
  - UDP 版 kernel stale-window 单次测量入口
  - 保留 `OUT_DIR META_ENV` 接口，内部使用共享 UDP canary harness
  - 输出目录内会产出 `run_001/` 以及 `per_flow_udp.csv`
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || $# -lt 2 ]]; then
  usage
  exit $([[ $# -lt 2 ]] && echo 2 || echo 0)
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
CONTROLLER="$SCRIPT_DIR/ospf_udp_measurement.py"

OUT_DIR="$1"
META_ENV="$2"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "请使用 root 运行。" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }
[[ -f "$CONTROLLER" ]] || { echo "缺少控制器: $CONTROLLER" >&2; exit 2; }
[[ -f "$META_ENV" ]] || { echo "缺少 meta.env: $META_ENV" >&2; exit 2; }

mkdir -p "$OUT_DIR"

python3 "$CONTROLLER" run \
  --out-dir "$OUT_DIR" \
  --meta-env "$META_ENV" \
  --flowset-mode "${FLOWSET_MODE:-fault_edge_only}" \
  2>&1 | tee "$OUT_DIR/test.log"
