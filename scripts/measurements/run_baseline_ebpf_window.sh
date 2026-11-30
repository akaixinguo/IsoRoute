#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

TARGET=${1:-fpm-agent}
IDLE_MS=${2:-5000}
MAX_SEC=${3:-180}

BASE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TMPL="$BASE_DIR/baseline_ebpf_window.bt.tmpl"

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

tmp="$(mktemp -d /tmp/baseline-ebpf-window.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

bt="$tmp/ebpf_window.bt"
sed \
  -e "s/{{TARGET_COND}}/${target_cond}/g" \
  -e "s/{{IDLE_MS}}/${IDLE_MS}/g" \
  -e "s/{{MAX_SEC}}/${MAX_SEC}/g" \
  "$TMPL" >"$bt"

bpftrace -q "$bt" | awk '
BEGIN {
  window_ms = "";
  have_final = 0;
  sum_ok = 0;
  sum_ops = 0;
}

{
  if ($0 ~ /^FINAL[[:space:]]+ops=/) {
    have_final = 1;
    if (match($0, /window_ms=[0-9]+/)) {
      window_ms = substr($0, RSTART + 10, RLENGTH - 10);
    }
    next;
  }

  if (match($0, /^@cmd_cnt\[[0-9]+\]:[[:space:]]+[0-9]+/)) {
    cmd = 0;
    cnt = 0;
    if (match($0, /@cmd_cnt\[[0-9]+\]/)) {
      s = substr($0, RSTART, RLENGTH);
      gsub(/[^0-9]/, "", s);
      cmd = s + 0;
    }
    if (match($0, /:[[:space:]]+[0-9]+/)) {
      s2 = substr($0, RSTART, RLENGTH);
      gsub(/[^0-9]/, "", s2);
      cnt = s2 + 0;
    }
    sum_ok += cnt;
    if (cmd == 2 || cmd == 3) { sum_ops += cnt; }
    print $0;
    next;
  }

  print $0;
}

END {
  if (have_final) {
    if (window_ms == "") { window_ms = 0; }
    printf("FINAL ops=%d total_ok_syscalls=%d window_ms=%d\n", sum_ops, sum_ok, window_ms);
  }
}'
