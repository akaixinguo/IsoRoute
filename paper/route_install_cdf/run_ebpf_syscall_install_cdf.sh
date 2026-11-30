#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_ebpf_syscall_install_cdf.sh [OUT_DIR] [TARGET] [IDLE_MS] [MAX_SEC]
  sudo ./run_ebpf_syscall_install_cdf.sh --check

参数:
  OUT_DIR   输出目录, 默认 /tmp/route_install_cdf_ebpf_<timestamp>
  TARGET    逗号分隔 comm/pid, 默认 fpm-agent
  IDLE_MS   idle 超过该值自动退出, 默认 5000
  MAX_SEC   最大运行秒数, 默认 180

输出(统一格式):
  OUT_DIR/program.bt
  OUT_DIR/raw.txt
  OUT_DIR/meta.csv
  OUT_DIR/lag_hist.csv
  OUT_DIR/aux_hist.csv
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ "${1:-}" == "--check" ]]; then
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "需要 root 权限运行：sudo $0 --check" >&2
    exit 1
  fi
  if ! command -v bpftrace >/dev/null 2>&1; then
    echo "未安装 bpftrace" >&2
    exit 2
  fi
  echo "bpftrace: $(bpftrace --version 2>/dev/null | head -n1 || true)"
  echo "kernel: $(uname -r)"
  echo -n "tracepoint:syscalls:sys_enter_bpf "
  [[ -e /sys/kernel/debug/tracing/events/syscalls/sys_enter_bpf/id || -e /sys/kernel/tracing/events/syscalls/sys_enter_bpf/id ]] && echo OK || echo MISS
  echo -n "tracepoint:syscalls:sys_exit_bpf "
  [[ -e /sys/kernel/debug/tracing/events/syscalls/sys_exit_bpf/id || -e /sys/kernel/tracing/events/syscalls/sys_exit_bpf/id ]] && echo OK || echo MISS
  exit 0
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

OUT_DIR="${1:-/tmp/route_install_cdf_ebpf_$(date +%Y%m%d_%H%M%S)}"
TARGET="${2:-fpm-agent}"
IDLE_MS="${3:-5000}"
MAX_SEC="${4:-180}"

if ! command -v bpftrace >/dev/null 2>&1; then
  echo "未安装 bpftrace" >&2
  exit 2
fi

if ! [[ "$IDLE_MS" =~ ^[0-9]+$ ]]; then
  echo "非法 IDLE_MS: $IDLE_MS" >&2
  exit 3
fi
if ! [[ "$MAX_SEC" =~ ^[0-9]+$ ]] || [[ "$MAX_SEC" -le 0 ]]; then
  echo "非法 MAX_SEC: $MAX_SEC" >&2
  exit 3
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
      echo "非法 TARGET: $t" >&2
      exit 3
    fi
  fi
done

mkdir -p "$OUT_DIR"

bt="$OUT_DIR/program.bt"
raw="$OUT_DIR/raw.txt"
err="$OUT_DIR/bpftrace.err"

cat >"$bt" <<BT
BEGIN
{
  @t0 = 0;
  @last = 0;
  @ok = 0;
  @err = 0;
  printf("READY\\n");
}

tracepoint:syscalls:sys_enter_bpf
{
  if (!( ${target_cond} )) { return; }
  \$cmd = (uint32)args->cmd;
  if (\$cmd != 2 && \$cmd != 3) { return; }
  @inflight_enter[tid] = (uint64)nsecs;
}

tracepoint:syscalls:sys_exit_bpf
/@inflight_enter[tid]/
{
  \$enter = (uint64)@inflight_enter[tid];
  delete(@inflight_enter[tid]);

  \$exit = (uint64)nsecs;

  if ((int64)args->ret < (int64)0) {
    @err = @err + 1;
    return;
  }

  @ok = @ok + 1;
  if (@t0 == 0) { @t0 = \$exit; }
  if (\$exit > (uint64)@last) { @last = \$exit; }

  \$lag_us = (uint64)((\$exit - (uint64)@t0) / 1000);
  @lag_us = hist(\$lag_us);

  \$dur_us = (uint64)((\$exit - \$enter) / 1000);
  @dur_us = hist(\$dur_us);
}

interval:s:1
{
  if (@ok > 0) {
    \$window_ms = (uint64)(((uint64)@last - (uint64)@t0) / 1000000);
    \$idle_ms = (uint64)(((uint64)nsecs - (uint64)@last) / 1000000);
    printf("STAT,%llu,%llu,%llu,%llu\\n", (uint64)nsecs, (uint64)@ok, \$window_ms, \$idle_ms);
    if (\$idle_ms > (uint64)$IDLE_MS) { exit(); }
  }
}

interval:s:$MAX_SEC
{
  exit();
}

END
{
  \$window_ms = 0;
  if (@ok > 0) {
    \$window_ms = (uint64)(((uint64)@last - (uint64)@t0) / 1000000);
  }
  printf("FINAL,%llu,%llu,%llu,%llu,%llu\\n", (uint64)@t0, (uint64)@last, (uint64)@ok, (uint64)@err, \$window_ms);
  printf("LAG_HIST_BEGIN\\n");
  print(@lag_us);
  printf("LAG_HIST_END\\n");
  printf("AUX_HIST_BEGIN\\n");
  print(@dur_us);
  printf("AUX_HIST_END\\n");
  printf("END\\n");
  clear(@lag_us);
  clear(@dur_us);
  clear(@t0);
  clear(@last);
  clear(@ok);
  clear(@err);
  clear(@inflight_enter);
}
BT

: >"$raw"
: >"$err"

parse_hist_section() {
  local start_marker="$1" end_marker="$2" kind="$3" out_csv="$4"
  awk -v OFS=',' -v START="$start_marker" -v END_MARK="$end_marker" -v KIND="$kind" '
function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
BEGIN { inside=0; print "kind,range_lo_us,range_hi_us,count" }
$0 == START { inside=1; next }
inside==0 { next }
$0 == END_MARK { inside=0; next }
{
  line = trim($0)
  if (line == "" || line ~ /^@/ || substr(line, 1, 1) == "|" || line ~ /^-+$/) next
  if (substr(line, 1, 1) == "[" && index(line, "]") > 0) {
    rb = index(line, "]");
    b = substr(line, 2, rb - 2);
    rest = substr(line, rb + 1);
    sub(/^[ \t]+/, "", rest);
    cnt = rest;
    sub(/[^0-9].*$/, "", cnt);
    if (b ~ /^[0-9]+$/ && cnt ~ /^[0-9]+$/ && index(line, ",") == 0) {
      print KIND, b + 0, b + 0, cnt + 0
      next
    }
  }
  if (substr(line, 1, 1) == "[" && index(line, ",") > 0) {
    rp = index(line, ")");
    close_ch = ")";
    if (rp == 0) { rp = index(line, "]"); close_ch = "]"; }
    if (rp > 0) {
      inside = substr(line, 2, rp - 2);
      n = split(inside, parts, ",");
      if (n >= 2) {
        lo = trim(parts[1]);
        hi = trim(parts[2]);
        rest = substr(line, rp + 1);
        sub(/^[ \t]+/, "", rest);
        cnt = rest;
        sub(/[^0-9].*$/, "", cnt);
        if (lo ~ /^[0-9]+$/ && cnt ~ /^[0-9]+$/) {
          if (hi ~ /^[0-9]+$/) { hi_out = (close_ch == ")" ? (hi + 0) - 1 : (hi + 0)); }
          else { hi_out = -1; }
          print KIND, lo + 0, hi_out, cnt + 0
          next
        }
      }
    }
  }
  if (match(line, /^\\[([0-9]+),[ \t]*([0-9]+)\\)[ \t]+([0-9]+)/, m)) {
    print KIND, m[1]+0, (m[2]+0)-1, m[3]+0
    next
  }
  if (match(line, /^\\[([0-9]+),[ \t]*([0-9]+)\\][ \t]+([0-9]+)/, m2)) {
    print KIND, m2[1]+0, m2[2]+0, m2[3]+0
    next
  }
  if (match(line, /^\\[([0-9]+),[ \t]*\\.[^\\]]*\\)[ \t]+([0-9]+)/, m3)) {
    print KIND, m3[1]+0, -1, m3[2]+0
    next
  }
}
' "$raw" >"$out_csv"
}

write_meta() {
  local meta="$OUT_DIR/meta.csv"
  kernel="$(uname -r 2>/dev/null || true)"
  awk -v OFS=',' -v MODE="ebpf_syscall" -v TARGET="$TARGET" -v IDLE_MS="$IDLE_MS" -v MAX_SEC="$MAX_SEC" -v KERNEL="$kernel" '
BEGIN {
  print "key,value"
  print "mode", MODE
  print "target", TARGET
  print "idle_ms", IDLE_MS
  print "max_sec", MAX_SEC
  print "kernel", KERNEL
}
$1 ~ /^FINAL,/ {
  split($0, a, ",")
  print "t0_ns", a[2]
  print "last_ns", a[3]
  print "ok", a[4]
  print "err", a[5]
  print "window_ms", a[6]
}
' "$raw" >"$meta"
}

bpftrace -q "$bt" >"$raw" 2>>"$err" || true

write_meta
parse_hist_section "LAG_HIST_BEGIN" "LAG_HIST_END" "lag_us" "$OUT_DIR/lag_hist.csv"
parse_hist_section "AUX_HIST_BEGIN" "AUX_HIST_END" "dur_us" "$OUT_DIR/aux_hist.csv"

printf 'out_dir=%s\n' "$OUT_DIR"
