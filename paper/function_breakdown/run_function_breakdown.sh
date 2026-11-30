#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_function_breakdown.sh [DURATION_SEC] [OUT_DIR] [TARGETS]
  sudo ./run_function_breakdown.sh --check

参数:
  DURATION_SEC   采样时长(秒), 默认 30
  OUT_DIR        输出目录, 默认 /tmp/function_breakdown_<timestamp>
  TARGETS        逗号分隔 comm/pid；也可用 all 表示不过滤, 默认 all

测量函数(base聚合):
  fib_table_insert
  fib_insert_alias
  rtmsg_fib
  netlink_broadcast_filtered

输出:
  OUT_DIR/program.bt
  OUT_DIR/raw.txt
  OUT_DIR/bpftrace.err
  OUT_DIR/symbols.csv
  OUT_DIR/summary.csv
  OUT_DIR/hist.csv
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

  rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
  echo -n "kallsyms:rtnl_mutex "
  [[ -n "$rtnl_mutex_sym" ]] && echo "OK ($rtnl_mutex_sym)" || echo MISS
  echo -n "kallsyms:__mutex_lock "
  grep -qw "__mutex_lock" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
  echo -n "kallsyms:mutex_lock "
  grep -qw "mutex_lock" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
  echo -n "kallsyms:mutex_unlock "
  grep -qw "mutex_unlock" /proc/kallsyms 2>/dev/null && echo OK || echo MISS

  for f in fib_table_insert fib_insert_alias rtmsg_fib netlink_broadcast_filtered; do
    echo -n "kallsyms:${f} "
    grep -qw "$f" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
  done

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
OUT_DIR="${2:-/tmp/function_breakdown_$(date +%Y%m%d_%H%M%S)}"
TARGETS="${3:-all}"

if ! [[ "$DURATION_SEC" =~ ^[0-9]+$ ]] || [[ "$DURATION_SEC" -le 0 ]]; then
  echo "非法 DURATION_SEC: $DURATION_SEC" >&2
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

tmp="$(mktemp -d /tmp/function-breakdown.XXXXXX)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

cmd_bin="/usr/bin/true"
if [[ ! -x "$cmd_bin" ]]; then
  cmd_bin="/bin/true"
fi

rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
if [[ -z "$rtnl_mutex_sym" ]]; then
  echo "无法在 /proc/kallsyms 中解析 rtnl_mutex 符号" >&2
  exit 4
fi

MAX_SYMS_PER_BASE="${MAX_SYMS_PER_BASE:-20}"

declare -a fn_list=(
  fib_table_insert
  fib_insert_alias
  rtmsg_fib
  netlink_broadcast_filtered
)

aff=""
if [[ -r /sys/kernel/tracing/available_filter_functions ]]; then
  aff="/sys/kernel/tracing/available_filter_functions"
elif [[ -r /sys/kernel/debug/tracing/available_filter_functions ]]; then
  aff="/sys/kernel/debug/tracing/available_filter_functions"
fi

declare -A status=()
declare -A syms_by_base=()
declare -a bases=()
declare -a actuals=()

for base in "${fn_list[@]}"; do
  mapfile -t sym_list < <(awk -v B="$base" '$2 ~ /[tTwW]/ && $3 ~ ("^"B"($|\\.)") {print $3}' /proc/kallsyms 2>/dev/null | head -n "$MAX_SYMS_PER_BASE")
  if [[ "${#sym_list[@]}" -eq 0 ]]; then
    status["$base"]="missing"
    continue
  fi
  for sym in "${sym_list[@]}"; do
    syms_by_base["$base"]+="${sym}"$'\n'
    if [[ -n "$aff" ]] && ! grep -qw "$sym" "$aff" 2>/dev/null; then
      status["$base|$sym"]="untraceable"
      continue
    fi
    bases+=("$base")
    actuals+=("$sym")
    status["$base|$sym"]="candidate"
  done
done

symbols_csv="$OUT_DIR/symbols.csv"
summary_csv="$OUT_DIR/summary.csv"
hist_csv="$OUT_DIR/hist.csv"
raw="$OUT_DIR/raw.txt"
bpf_err="$OUT_DIR/bpftrace.err"
bt="$tmp/program.bt"
bt_copy="$OUT_DIR/program.bt"

write_symbols_csv() {
  : >"$symbols_csv"
  echo "base,actual,status" >"$symbols_csv"
  echo "rtnl_mutex,$rtnl_mutex_sym,ok" >>"$symbols_csv"
  declare -A ok_sym=()
  for i in "${!bases[@]}"; do
    ok_sym["${bases[$i]}|${actuals[$i]}"]=1
  done
  for base in "${fn_list[@]}"; do
    if [[ -z "${syms_by_base[$base]:-}" ]]; then
      echo "$base,,${status[$base]:-missing}" >>"$symbols_csv"
      continue
    fi
    while IFS= read -r sym; do
      [[ -z "$sym" ]] && continue
      if [[ -n "${ok_sym[$base|$sym]:-}" ]]; then
        st="ok"
      else
        st="${status[$base|$sym]:-${status[$base]:-unknown}}"
        [[ "$st" == "candidate" ]] && st="probe_fail"
      fi
      echo "$base,$sym,$st" >>"$symbols_csv"
    done <<<"${syms_by_base[$base]}"
  done
}

if [[ "${#bases[@]}" -eq 0 ]]; then
  write_symbols_csv
  echo "未解析到任何可加载的目标函数探针" >&2
  exit 5
fi

generate_bt() {
  {
    echo 'BEGIN {'
    echo '  printf("FUNCTION_BREAKDOWN_START\n");'
    echo "  printf(\"duration_sec=${DURATION_SEC}\\n\");"
    echo "  printf(\"targets=${TARGETS}\\n\");"
    echo "  printf(\"sym_rtnl_mutex=${rtnl_mutex_sym}\\n\");"
    echo '  printf("CNT_HDR,func,count,sum_ns,avg_ns,min_ns,max_ns\n");'
    echo '}'
    echo ''
    echo "kprobe:__mutex_lock /arg0 == kaddr(\"${rtnl_mutex_sym}\") && (${target_cond}) && @mw_s[tid] == 0/ {"
    echo '  @mw_s[tid] = nsecs;'
    echo '  @mw_src[tid] = 1;'
    echo '}'
    echo ''
    echo "kprobe:mutex_lock /arg0 == kaddr(\"${rtnl_mutex_sym}\") && (${target_cond}) && @mw_s[tid] == 0/ {"
    echo '  @mw_s[tid] = nsecs;'
    echo '  @mw_src[tid] = 2;'
    echo '}'
    echo ''
    echo 'kretprobe:__mutex_lock /@mw_src[tid] == 1/ {'
    echo '  $d = (uint64)(nsecs - @mw_s[tid]);'
    echo '  delete(@mw_s[tid]); delete(@mw_src[tid]);'
    echo '  @rtnl_mutex_wait_cnt = @rtnl_mutex_wait_cnt + 1;'
    echo '  @rtnl_mutex_wait_sum_ns = @rtnl_mutex_wait_sum_ns + $d;'
    echo '  @hold[tid] = 1;'
    echo '}'
    echo ''
    echo 'kretprobe:mutex_lock /@mw_src[tid] == 2/ {'
    echo '  $d = (uint64)(nsecs - @mw_s[tid]);'
    echo '  delete(@mw_s[tid]); delete(@mw_src[tid]);'
    echo '  @rtnl_mutex_wait_cnt = @rtnl_mutex_wait_cnt + 1;'
    echo '  @rtnl_mutex_wait_sum_ns = @rtnl_mutex_wait_sum_ns + $d;'
    echo '  @hold[tid] = 1;'
    echo '}'
    echo ''
    echo "kprobe:mutex_unlock /arg0 == kaddr(\"${rtnl_mutex_sym}\") && @hold[tid] && (${target_cond})/ {"
    echo '  delete(@hold[tid]);'
    echo '  delete(@mw_s[tid]);'
    echo '  delete(@mw_src[tid]);'
    echo '}'
    echo ''

    for i in "${!bases[@]}"; do
      base="${bases[$i]}"
      sym="${actuals[$i]}"
      echo "kprobe:${sym} /@hold[tid] && (${target_cond})/ {"
      echo "  @depth[tid,\"${base}\"] = @depth[tid,\"${base}\"] + 1;"
      echo "  @st[tid,\"${base}\",@depth[tid,\"${base}\"]] = nsecs;"
      echo '}'
      echo ''
      echo "kretprobe:${sym} /@depth[tid,\"${base}\"] > 0/ {"
      echo "  \$lvl = @depth[tid,\"${base}\"];"
      echo "  \$t0 = @st[tid,\"${base}\",\$lvl];"
      echo '  $d = (uint64)(nsecs - $t0);'
      echo "  @cnt[\"${base}\"] = @cnt[\"${base}\"] + 1;"
      echo "  @sum_ns[\"${base}\"] = @sum_ns[\"${base}\"] + \$d;"
      echo "  if (@cnt[\"${base}\"] == 1 || \$d < @min_ns[\"${base}\"]) { @min_ns[\"${base}\"] = \$d; }"
      echo "  if (@cnt[\"${base}\"] == 1 || \$d > @max_ns[\"${base}\"]) { @max_ns[\"${base}\"] = \$d; }"
      echo "  @hist[\"${base}\"] = hist(\$d);"
      echo "  delete(@st[tid,\"${base}\",\$lvl]);"
      echo "  @depth[tid,\"${base}\"] = \$lvl - 1;"
      echo '}'
      echo ''
    done

    echo 'END {'
    echo '  printf("RTNL_MUTEX_WAIT_TOTAL,%llu,%llu\n", @rtnl_mutex_wait_cnt, @rtnl_mutex_wait_sum_ns);'
    echo '  printf("CNT_MAP\n"); print(@cnt);'
    echo '  printf("SUM_MAP\n"); print(@sum_ns);'
    echo '  printf("MIN_MAP\n"); print(@min_ns);'
    echo '  printf("MAX_MAP\n"); print(@max_ns);'
    echo '  printf("HIST_MAP\n"); print(@hist);'
    echo '  printf("FUNCTION_BREAKDOWN_END\n");'
    echo '  clear(@mw_s); clear(@mw_src); clear(@hold); clear(@st); clear(@depth);'
    echo '  clear(@rtnl_mutex_wait_cnt); clear(@rtnl_mutex_wait_sum_ns);'
    echo '  clear(@cnt); clear(@sum_ns); clear(@min_ns); clear(@max_ns); clear(@hist);'
    echo '}'
  } >"$bt"
}

prune_bad_probe_once() {
  local err_file="$1"
  local bad_sym
  bad_sym="$(sed -nE 's/^ERROR: Error loading program: k(ret)?probe:([^ ]+).*/\2/p' "$err_file" | head -n1 || true)"
  [[ -z "$bad_sym" ]] && return 1

  new_bases=()
  new_actuals=()
  for i in "${!bases[@]}"; do
    b="${bases[$i]}"
    s="${actuals[$i]}"
    if [[ "$s" == "$bad_sym" ]]; then
      status["$b|$s"]="load_fail"
    else
      new_bases+=("$b")
      new_actuals+=("$s")
    fi
  done
  bases=("${new_bases[@]}")
  actuals=("${new_actuals[@]}")
  return 0
}

validate_and_prune() {
  local attempt=0
  while true; do
    attempt=$((attempt + 1))
    : >"$bpf_err"
    generate_bt
    cp -f "$bt" "$bt_copy" 2>/dev/null || true

    set +e
    bpftrace -q "$bt" -c "$cmd_bin" >/dev/null 2>"$bpf_err"
    vrc=$?
    set -e

    if [[ "$vrc" -eq 0 ]]; then
      return 0
    fi
    if prune_bad_probe_once "$bpf_err"; then
      if [[ "${#bases[@]}" -eq 0 ]]; then
        write_symbols_csv
        echo "所有目标函数探针均无法加载，请检查内核符号/配置" >&2
        echo "stderr: $bpf_err" >&2
        exit 6
      fi
      if [[ "$attempt" -lt 50 ]]; then
        continue
      fi
    fi
    write_symbols_csv
    sed -n '1,120p' "$bpf_err" >&2 || true
    echo "stderr: $bpf_err" >&2
    echo "bt: $bt_copy" >&2
    exit 1
  done
}

run_capture() {
  : >"$raw"
  : >"$bpf_err"
  cp -f "$bt" "$bt_copy" 2>/dev/null || true

  attach_timeout="${ATTACH_TIMEOUT_SEC:-60}"
  start_seen=0
  stop_sent=0
  launch_sec="$SECONDS"
  start_sec=0

  coproc BT_PROC { exec bpftrace -q "$bt" 2>"$bpf_err"; }
  bt_pid="${BT_PROC_PID:-0}"

  while true; do
    if IFS= read -r -t 1 line <&"${BT_PROC[0]}"; then
      printf '%s\n' "$line" | tee -a "$raw"
      if [[ "$start_seen" -eq 0 && "$line" == "FUNCTION_BREAKDOWN_START" ]]; then
        start_seen=1
        start_sec="$SECONDS"
      fi
    else
      if ! kill -0 "$bt_pid" 2>/dev/null; then
        break
      fi
    fi

    if [[ "$start_seen" -eq 0 && $((SECONDS - launch_sec)) -ge "$attach_timeout" ]]; then
      kill -INT "$bt_pid" 2>/dev/null || true
      stop_sent=1
      break
    fi

    if [[ "$start_seen" -eq 1 && "$stop_sent" -eq 0 && $((SECONDS - start_sec)) -ge "$DURATION_SEC" ]]; then
      kill -INT "$bt_pid" 2>/dev/null || true
      stop_sent=1
    fi
  done

  wait "$bt_pid" 2>/dev/null || true
  rc=$?

  if [[ "$start_seen" -eq 0 ]]; then
    sed -n '1,120p' "$bpf_err" >&2 || true
    echo "stderr: $bpf_err" >&2
    echo "bt: $bt_copy" >&2
    echo "未在 ${attach_timeout}s 内完成 attach（未看到 START），可能探针过多或系统繁忙" >&2
    return 7
  fi

  if [[ "$rc" -ne 0 ]]; then
    sed -n '1,120p' "$bpf_err" >&2 || true
    echo "stderr: $bpf_err" >&2
    echo "bt: $bt_copy" >&2
    return "$rc"
  fi
  return 0
}

write_summary_csv() {
  awk -v OFS=',' '
function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
function parse_kv(line, prefix, out,   p1, rest, p2, key, vpos, val) {
  if (index(line, prefix) != 1) return 0
  p1 = index(line, "\"")
  if (p1 <= 0) return 0
  rest = substr(line, p1 + 1)
  p2 = index(rest, "\"")
  if (p2 <= 0) return 0
  key = substr(rest, 1, p2 - 1)
  vpos = index(line, ":")
  if (vpos <= 0) return 0
  val = trim(substr(line, vpos + 1)) + 0
  out[key] = val
  return 1
}
BEGIN { print "func,count,sum_ns,avg_ns,min_ns,max_ns" }
{
  line=trim($0)
  if (parse_kv(line, "@cnt[", c)) next
  if (parse_kv(line, "@sum_ns[", s)) next
  if (parse_kv(line, "@min_ns[", lo)) next
  if (parse_kv(line, "@max_ns[", hi)) next
}
END {
  for (f in c) {
    avg = (c[f]>0 ? s[f]/c[f] : 0)
    print f,c[f],s[f],avg,lo[f]+0,hi[f]+0
  }
}
' "$raw" | { head -n1; tail -n+2 | sort -t',' -k3,3nr; } >"$summary_csv" || true
}

write_hist_csv() {
  awk -v OFS=',' '
function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
BEGIN { print "func,range_lo_ns,range_hi_ns,count" }
{
  line=trim($0)
  if (index(line, "@hist[\"") == 1) {
    p1 = index(line, "\"")
    rest = substr(line, p1 + 1)
    p2 = index(rest, "\"")
    if (p2 > 0) {
      cur = substr(rest, 1, p2 - 1)
      in_hist = 1
      next
    }
  }
  if (in_hist==1 && line ~ /^@/ && index(line, "@hist[\"") != 1) { in_hist=0; cur=""; next }
  if (in_hist==1 && cur!="") {
    if (match(line, /^\[([0-9]+),[ \t]*([0-9]+)\)[ \t]+([0-9]+)/, m2)) {
      print cur, m2[1]+0, (m2[2]+0)-1, m2[3]+0
      next
    }
    if (match(line, /^\[([0-9]+),[ \t]*([0-9]+)\][ \t]+([0-9]+)/, m3)) {
      print cur, m3[1]+0, m3[2]+0, m3[3]+0
      next
    }
    if (match(line, /^\[([0-9]+),[ \t]*\.[^\]]*\)[ \t]+([0-9]+)/, m4)) {
      print cur, m4[1]+0, -1, m4[2]+0
      next
    }
  }
}
' "$raw" >"$hist_csv" || true
}

echo "OUT_DIR=$OUT_DIR"
echo "DURATION_SEC=$DURATION_SEC TARGETS=$TARGETS"
echo "MAX_SYMS_PER_BASE=$MAX_SYMS_PER_BASE"

validate_and_prune
run_capture || exit $?
write_symbols_csv
write_summary_csv
write_hist_csv

echo "DONE"
