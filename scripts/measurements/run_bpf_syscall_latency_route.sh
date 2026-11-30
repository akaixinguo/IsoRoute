#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

TARGET=${1:-fpm-agent}
IDLE_MS=${2:-5000}
MAX_SEC=${3:-180}
SLOW_NS=${4:-0}

BASE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TMPL="$BASE_DIR/bpf_syscall_latency_route.bt.tmpl"

if ! command -v bpftrace >/dev/null 2>&1; then
  echo "未安装 bpftrace" >&2
  exit 2
fi

target_cond="0"
IFS=',' read -r -a targets <<<"$TARGET"
for t in "${targets[@]}"; do
  t="${t// }"
  [[ -z "${t}" ]] && continue
  if [[ "$t" =~ ^[0-9]+$ ]]; then
    target_cond="$target_cond || pid == $t"
  else
    if [[ "$t" =~ ^[a-zA-Z0-9._-]+$ ]]; then
      target_cond="$target_cond || comm == \"$t\""
    else
      echo "非法 target: $t" >&2
      exit 3
    fi
  fi
done

tmp="$(mktemp -d /tmp/bpf-syscall-lat-route.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

bt="$tmp/lat_route.bt"
sed \
  -e "s/{{TARGET_COND}}/${target_cond}/g" \
  -e "s/{{IDLE_MS}}/${IDLE_MS}/g" \
  -e "s/{{MAX_SEC}}/${MAX_SEC}/g" \
  -e "s/{{SLOW_NS}}/${SLOW_NS}/g" \
  "$TMPL" >"$bt"

bpftrace -q "$bt"

