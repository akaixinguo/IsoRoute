#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_rtnl_lock_contention_stacks.sh [DURATION_SEC] [THRESHOLD_US] [OUT_DIR] [TARGETS]
  sudo ./run_rtnl_lock_contention_stacks.sh --check

参数:
  DURATION_SEC   采样时长(秒), 默认 30
  THRESHOLD_US   仅统计 >= 该阈值的事件到 stacks 聚合, 默认 1000
  OUT_DIR        输出目录, 默认 /tmp/rtnl_lock_contention_<timestamp>
  TARGETS        逗号分隔的 comm 或 pid；也可用 all 表示不过滤
               例: "zebra,zebra_dplane,sharpd" 或 "1234,5678" 或 "all"
               默认 zebra,zebra_dplane,sharpd

输出:
  OUT_DIR/raw.txt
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
  echo -n "kallsyms:rtnl_lock "
  rtnl_lock_sym="$(awk '$3 ~ /^rtnl_lock/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
  if [[ -n "$rtnl_lock_sym" ]]; then
    echo "OK ($rtnl_lock_sym)"
  else
    echo MISS
  fi
  echo -n "kallsyms:rtnl_unlock "
  rtnl_unlock_sym="$(awk '$3 ~ /^rtnl_unlock/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
  if [[ -n "$rtnl_unlock_sym" ]]; then
    echo "OK ($rtnl_unlock_sym)"
  else
    echo MISS
  fi
  echo -n "kallsyms:rtnl_mutex "
  rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
  if [[ -n "$rtnl_mutex_sym" ]]; then
    echo "OK ($rtnl_mutex_sym)"
  else
    echo MISS
  fi
  echo -n "kallsyms:__mutex_lock "
  grep -qw "__mutex_lock" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
  exit 0
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

if ! command -v bpftrace >/dev/null 2>&1; then
  echo "未安装 bpftrace" >&2
  exit 2
fi

DURATION_SEC="${1:-30}"
THRESHOLD_US="${2:-1000}"
OUT_DIR="${3:-/tmp/rtnl_lock_contention_$(date +%Y%m%d_%H%M%S)}"
TARGETS="${4:-zebra,zebra_dplane,sharpd}"

if ! [[ "$DURATION_SEC" =~ ^[0-9]+$ ]] || [[ "$DURATION_SEC" -le 0 ]]; then
  echo "非法 DURATION_SEC: $DURATION_SEC" >&2
  exit 3
fi
if ! [[ "$THRESHOLD_US" =~ ^[0-9]+$ ]]; then
  echo "非法 THRESHOLD_US: $THRESHOLD_US" >&2
  exit 3
fi

target_cond="0"
if [[ "$TARGETS" == "all" || "$TARGETS" == "*" ]]; then
  target_cond="1"
else
  IFS=',' read -r -a targets <<<"$TARGETS"
  for t in "${targets[@]}"; do
    t="${t// }"
    [[ -z "$t" ]] && continue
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
fi

mkdir -p "$OUT_DIR"

tmp="$(mktemp -d /tmp/rtnl-lock-contention.XXXXXX)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

bt="$tmp/rtnl_lock_contention.bt"
thresh_ns=$((THRESHOLD_US * 1000))

rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
rtnl_lock_sym="$(awk '$3 ~ /^rtnl_lock/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
rtnl_unlock_sym="$(awk '$3 ~ /^rtnl_unlock/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"

if [[ -z "$rtnl_lock_sym" || -z "$rtnl_unlock_sym" ]]; then
  echo "无法在 /proc/kallsyms 中解析 rtnl_lock/rtnl_unlock 符号" >&2
  exit 4
fi

if [[ -n "$rtnl_mutex_sym" ]]; then
  cat >"$bt" <<EOF
BEGIN {
  printf("RTNL_LOCK_CONTENTION_START\\n");
  printf("duration_sec=${DURATION_SEC} threshold_us=${THRESHOLD_US}\\n");
  printf("targets=${TARGETS}\\n");
  printf("sym_rtnl_lock=${rtnl_lock_sym}\\n");
  printf("sym_rtnl_unlock=${rtnl_unlock_sym}\\n");
  printf("sym_rtnl_mutex=${rtnl_mutex_sym}\\n");
}

kprobe:__mutex_lock /arg0 == kaddr("${rtnl_mutex_sym}") && (${target_cond})/ {
  @mw_s[tid] = nsecs;
  @mw_kstack[tid] = kstack();
}

kretprobe:__mutex_lock /@mw_s[tid]/ {
  \$d = (int64)(nsecs - @mw_s[tid]);
  @rtnl_mutex_wait_cnt = count();
  @rtnl_mutex_wait_sum_ns = sum(\$d);
  if (\$d >= ${thresh_ns}) {
    @rtnl_mutex_wait_stacks_sum_ns[@mw_kstack[tid]] = sum(\$d);
    @rtnl_mutex_wait_stacks_cnt[@mw_kstack[tid]] = count();
  }
  delete(@mw_s[tid]);
  delete(@mw_kstack[tid]);
}

kprobe:${rtnl_lock_sym} /(${target_cond})/ {
  @rl_s[tid] = nsecs;
  @rl_kstack[tid] = kstack();
}

kretprobe:${rtnl_lock_sym} /@rl_s[tid]/ {
  \$d = (int64)(nsecs - @rl_s[tid]);
  @rtnl_lock_wait_cnt = count();
  @rtnl_lock_wait_sum_ns = sum(\$d);
  if (\$d >= ${thresh_ns}) {
    @rtnl_lock_wait_stacks_sum_ns[@rl_kstack[tid]] = sum(\$d);
    @rtnl_lock_wait_stacks_cnt[@rl_kstack[tid]] = count();
  }
  @hold_s[tid] = nsecs;
  delete(@rl_s[tid]);
  delete(@rl_kstack[tid]);
}

kprobe:${rtnl_unlock_sym} /@hold_s[tid] && (${target_cond})/ {
  \$h = (int64)(nsecs - @hold_s[tid]);
  @rtnl_lock_hold_cnt = count();
  @rtnl_lock_hold_sum_ns = sum(\$h);
  if (\$h >= ${thresh_ns}) {
    @rtnl_lock_hold_stacks_sum_ns[kstack()] = sum(\$h);
    @rtnl_lock_hold_stacks_cnt[kstack()] = count();
  }
  delete(@hold_s[tid]);
}

END {
  printf("RTNL_MUTEX_WAIT_STACKS_SUM_NS\\n");
  print(@rtnl_mutex_wait_stacks_sum_ns);
  printf("RTNL_MUTEX_WAIT_STACKS_CNT\\n");
  print(@rtnl_mutex_wait_stacks_cnt);
  printf("RTNL_LOCK_WAIT_STACKS_SUM_NS\\n");
  print(@rtnl_lock_wait_stacks_sum_ns);
  printf("RTNL_LOCK_WAIT_STACKS_CNT\\n");
  print(@rtnl_lock_wait_stacks_cnt);
  printf("RTNL_LOCK_HOLD_STACKS_SUM_NS\\n");
  print(@rtnl_lock_hold_stacks_sum_ns);
  printf("RTNL_LOCK_HOLD_STACKS_CNT\\n");
  print(@rtnl_lock_hold_stacks_cnt);
  printf("RTNL_LOCK_CONTENTION_END\\n");
}
EOF
else
  cat >"$bt" <<EOF
BEGIN {
  printf("RTNL_LOCK_CONTENTION_START\\n");
  printf("duration_sec=${DURATION_SEC} threshold_us=${THRESHOLD_US}\\n");
  printf("targets=${TARGETS}\\n");
  printf("sym_rtnl_lock=${rtnl_lock_sym}\\n");
  printf("sym_rtnl_unlock=${rtnl_unlock_sym}\\n");
}

kprobe:${rtnl_lock_sym} /(${target_cond})/ {
  @rl_s[tid] = nsecs;
  @rl_kstack[tid] = kstack();
}

kretprobe:${rtnl_lock_sym} /@rl_s[tid]/ {
  \$d = (int64)(nsecs - @rl_s[tid]);
  @rtnl_lock_wait_cnt = count();
  @rtnl_lock_wait_sum_ns = sum(\$d);
  if (\$d >= ${thresh_ns}) {
    @rtnl_lock_wait_stacks_sum_ns[@rl_kstack[tid]] = sum(\$d);
    @rtnl_lock_wait_stacks_cnt[@rl_kstack[tid]] = count();
  }
  @hold_s[tid] = nsecs;
  delete(@rl_s[tid]);
  delete(@rl_kstack[tid]);
}

kprobe:${rtnl_unlock_sym} /@hold_s[tid] && (${target_cond})/ {
  \$h = (int64)(nsecs - @hold_s[tid]);
  @rtnl_lock_hold_cnt = count();
  @rtnl_lock_hold_sum_ns = sum(\$h);
  if (\$h >= ${thresh_ns}) {
    @rtnl_lock_hold_stacks_sum_ns[kstack()] = sum(\$h);
    @rtnl_lock_hold_stacks_cnt[kstack()] = count();
  }
  delete(@hold_s[tid]);
}

END {
  printf("RTNL_LOCK_WAIT_STACKS_SUM_NS\\n");
  print(@rtnl_lock_wait_stacks_sum_ns);
  printf("RTNL_LOCK_WAIT_STACKS_CNT\\n");
  print(@rtnl_lock_wait_stacks_cnt);
  printf("RTNL_LOCK_HOLD_STACKS_SUM_NS\\n");
  print(@rtnl_lock_hold_stacks_sum_ns);
  printf("RTNL_LOCK_HOLD_STACKS_CNT\\n");
  print(@rtnl_lock_hold_stacks_cnt);
  printf("RTNL_LOCK_CONTENTION_END\\n");
}
EOF
fi

raw="$OUT_DIR/raw.txt"
top_csv="$OUT_DIR/top.csv"

echo "OUT_DIR=$OUT_DIR"
echo "DURATION_SEC=$DURATION_SEC THRESHOLD_US=$THRESHOLD_US TARGETS=$TARGETS"
echo "BT=$bt"

set +o pipefail
timeout -s INT "${DURATION_SEC}" bpftrace -q "$bt" | tee "$raw"
rc="${PIPESTATUS[0]:-0}"
set -o pipefail
if [[ "$rc" -eq 124 ]]; then
  rc=0
fi

tmp_top="$tmp/top.tmp.csv"
awk -v OFS=',' '
function ltrim(s) { sub(/^[ \t\r\n]+/, "", s); return s }
function rtrim(s) { sub(/[ \t\r\n]+$/, "", s); return s }
function trim(s) { return rtrim(ltrim(s)) }
function join_frames(a, n,   i, out) {
  out = ""
  for (i = 1; i <= n; i++) {
    if (a[i] == "") continue
    if (out == "") out = a[i]
    else out = out ";" a[i]
  }
  return out
}
function hotspot_from_folded(folded,   parts, n) {
  n = split(folded, parts, ";")
  if (n >= 2 && parts[1] ~ /^__mutex_lock(\+|$)/) return parts[2]
  if (n >= 1) return parts[1]
  return ""
}
BEGIN {
  section = ""
  in_entry = 0
  nframes = 0
  print "kind,count,sum_ns,avg_ns,sum_ms,avg_us,hotspot,stack_folded"
}
/^RTNL_MUTEX_WAIT_STACKS_SUM_NS$/ { section="mutex_sum"; next }
/^RTNL_MUTEX_WAIT_STACKS_CNT$/    { section="mutex_cnt"; next }
/^RTNL_LOCK_WAIT_STACKS_SUM_NS$/  { section="lock_wait_sum"; next }
/^RTNL_LOCK_WAIT_STACKS_CNT$/     { section="lock_wait_cnt"; next }
/^RTNL_LOCK_HOLD_STACKS_SUM_NS$/  { section="lock_hold_sum"; next }
/^RTNL_LOCK_HOLD_STACKS_CNT$/     { section="lock_hold_cnt"; next }

in_entry == 0 && section != "" && $0 ~ /^@/ && $0 ~ /\[$/ {
  in_entry = 1
  nframes = 0
  next
}

in_entry == 1 {
  if (match($0, /\]:[ \t]*([0-9]+)/, m)) {
    folded = join_frames(frames, nframes)
    key = section "|" folded
    val = m[1] + 0
    if (section ~ /_sum$/) sum[key] = val
    else cnt[key] = val
    in_entry = 0
    nframes = 0
    next
  }
  line = trim($0)
  if (line != "" && line != "]") {
    nframes++
    frames[nframes] = line
  }
  next
}

END {
  for (k in sum) {
    split(k, parts, "|")
    sec = parts[1]
    folded = parts[2]
    kind = ""
    if (sec == "mutex_sum") kind = "rtnl_mutex_wait"
    else if (sec == "lock_wait_sum") kind = "rtnl_lock_wait"
    else if (sec == "lock_hold_sum") kind = "rtnl_lock_hold"
    else continue

    cnt_key = sec
    sub(/_sum$/, "_cnt", cnt_key)
    cnt_val = cnt[cnt_key "|" folded] + 0
    sum_val = sum[k] + 0
    avg_ns = (cnt_val > 0 ? sum_val / cnt_val : 0)
    sum_ms = sum_val / 1000000.0
    avg_us = avg_ns / 1000.0
    hotspot = hotspot_from_folded(folded)
    printf "%s,%d,%.0f,%.0f,%.6f,%.6f,%s,%s\n", kind, cnt_val, sum_val, avg_ns, sum_ms, avg_us, hotspot, folded
  }
}
' "$raw" >"$tmp_top"

{ head -n1 "$tmp_top"; tail -n+2 "$tmp_top" | sort -t',' -k3,3nr; } >"$top_csv" || true

exit "$rc"
