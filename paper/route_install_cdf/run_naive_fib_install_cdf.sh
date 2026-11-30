#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_naive_fib_install_cdf.sh [OUT_DIR] [PROTO] [IDLE_MS] [MAX_SEC] [TRIGGER]
  sudo ./run_naive_fib_install_cdf.sh --check

参数:
  OUT_DIR   输出目录, 默认 /tmp/route_install_cdf_naive_<timestamp>
  PROTO     逗号分隔协议过滤, 默认 zebra (支持: bird,zebra,ospf,kernel 或数字)
  IDLE_MS   idle 超过该值自动退出, 默认 5000
  MAX_SEC   最大运行秒数, 默认 180
  TRIGGER   none|selftest, 默认 none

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
  echo -n "kallsyms:fib_table_insert "
  grep -qw "fib_table_insert" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
  exit 0
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

OUT_DIR="${1:-/tmp/route_install_cdf_naive_$(date +%Y%m%d_%H%M%S)}"
PROTO="${2:-zebra}"
IDLE_MS="${3:-5000}"
MAX_SEC="${4:-180}"
TRIGGER="${5:-none}"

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

proto_cond="0"
IFS=',' read -r -a protos <<<"$PROTO"
for p in "${protos[@]}"; do
  p="${p// }"
  [[ -z "$p" ]] && continue
  case "$p" in
    bird) p=12 ;;
    zebra) p=11 ;;
    ospf) p=188 ;;
    kernel) p=2 ;;
  esac
  if ! [[ "$p" =~ ^[0-9]+$ ]]; then
    echo "非法 PROTO: $p" >&2
    exit 3
  fi
  proto_cond="$proto_cond || \$proto == $p"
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

kprobe:fib_table_insert
{
  \$proto = ((struct fib_config *)arg2)->fc_protocol;
  if (!( ${proto_cond} )) { return; }

  \$ts = (uint64)nsecs;
  if (@t0 == 0) { @t0 = \$ts; }
  if (\$ts > (uint64)@last) { @last = \$ts; }

  @ok = @ok + 1;
  \$lag_us = (uint64)((\$ts - (uint64)@t0) / 1000);
  @lag_us = hist(\$lag_us);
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
  printf("AUX_HIST_END\\n");
  printf("END\\n");
  clear(@lag_us);
  clear(@t0);
  clear(@last);
  clear(@ok);
  clear(@err);
}
BT

: >"$raw"
: >"$err"

trigger() {
  case "$TRIGGER" in
    none)
      return 0
      ;;
    selftest)
      ip route add blackhole 203.0.113.0/24 2>/dev/null || true
      ip route del blackhole 203.0.113.0/24 2>/dev/null || true
      return 0
      ;;
    *)
      echo "非法 TRIGGER: $TRIGGER" >&2
      return 1
      ;;
  esac
}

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
  awk -v OFS=',' -v MODE="naive" -v PROTO="$PROTO" -v IDLE_MS="$IDLE_MS" -v MAX_SEC="$MAX_SEC" -v KERNEL="$kernel" '
BEGIN {
  print "key,value"
  print "mode", MODE
  print "proto", PROTO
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

coproc BT_PROC { exec bpftrace -q "$bt" 2>>"$err"; }
bt_pid="${BT_PROC_PID:-0}"
ready=0
while IFS= read -r line <&"${BT_PROC[0]}"; do
  printf '%s\n' "$line" | tee -a "$raw" >/dev/null
  if [[ "$ready" == "0" && "$line" == "READY" ]]; then
    ready=1
    trigger || true
  fi
done
wait "$bt_pid" 2>/dev/null || true

write_meta
parse_hist_section "LAG_HIST_BEGIN" "LAG_HIST_END" "lag_us" "$OUT_DIR/lag_hist.csv"
parse_hist_section "AUX_HIST_BEGIN" "AUX_HIST_END" "aux_us" "$OUT_DIR/aux_hist.csv"

printf 'out_dir=%s\n' "$OUT_DIR"
