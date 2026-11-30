#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

PROTO=${1:-188}         # e.g. "188", "11,188", "bird", "bird,11"
IDLE_MS=${2:-5000}
MAX_SEC=${3:-180}

BASE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TMPL="$BASE_DIR/baseline_fib_window_gap.bt.tmpl"

if ! command -v bpftrace >/dev/null 2>&1; then
  echo "未安装 bpftrace" >&2
  exit 2
fi

proto_cond="0"
IFS=',' read -r -a protos <<<"$PROTO"
for p in "${protos[@]}"; do
  p="${p// }"
  [[ -z "${p}" ]] && continue
  case "$p" in
    bird) p=12 ;;
    zebra) p=11 ;;
    ospf) p=188 ;;
    kernel) p=2 ;;
  esac
  if ! [[ "$p" =~ ^[0-9]+$ ]]; then
    echo "非法 proto: $p" >&2
    exit 3
  fi
  proto_cond="$proto_cond || \$proto == $p"
done

tmp="$(mktemp -d /tmp/baseline-fib-window-gap.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

bt="$tmp/fib_window_gap.bt"
sed \
  -e "s/{{PROTO_COND}}/${proto_cond}/g" \
  -e "s/{{IDLE_MS}}/${IDLE_MS}/g" \
  -e "s/{{MAX_SEC}}/${MAX_SEC}/g" \
  "$TMPL" >"$bt"

bpftrace -q "$bt"

