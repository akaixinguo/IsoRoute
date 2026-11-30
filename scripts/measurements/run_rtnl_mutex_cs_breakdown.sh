#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_rtnl_mutex_cs_breakdown.sh [DURATION_SEC] [OUT_DIR] [TARGETS] [FUNCS]
  sudo ./run_rtnl_mutex_cs_breakdown.sh --check

参数:
  DURATION_SEC   采样时长(秒), 默认 30；设为 0 表示持续采样直到收到停止信号
  OUT_DIR        输出目录, 默认 /tmp/rtnl_mutex_cs_breakdown_<timestamp>
  TARGETS        逗号分隔 comm/pid；也可用 all 表示不过滤, 默认 all
  FUNCS          逗号分隔函数名(以符号前缀匹配, 自动解析 llvm/isra/constprop 等变体并按 base 聚合)
                也可用预设名：ipv4_install / ipv4_update / ipv4_delete / ipv4_all
                默认: ipv4_update
  MAX_SYMS_PER_BASE  每个 base 最多探测的变体符号数, 默认 20

输出:
  OUT_DIR/raw.txt
  OUT_DIR/symbols.csv
  OUT_DIR/summary.csv
  OUT_DIR/hist.csv

环境变量:
  ATTACH_TIMEOUT_SEC   attach 等待超时，默认 60
  STOP_GRACE_SEC       发送停止信号后的等待宽限，默认 15
  HARD_TIMEOUT_SEC     整体硬超时；默认 ATTACH_TIMEOUT_SEC + DURATION_SEC + 60
  ENABLE_HIST          是否收集/导出直方图，默认 0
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
OUT_DIR="${2:-/tmp/rtnl_mutex_cs_breakdown_$(date +%Y%m%d_%H%M%S)}"
TARGETS="${3:-all}"
FUNCS="${4:-ipv4_update}"

FUNCS_IPV4_INSTALL="inet_rtm_newroute,fib_newroute,fib_table_insert,fib_create_info,fib_find_alias,fib_insert_alias,fib_notify,rtmsg_fib,call_fib_entry_notifiers,netlink_broadcast_filtered"
FUNCS_IPV4_UPDATE="$FUNCS_IPV4_INSTALL"
FUNCS_IPV4_DELETE="inet_rtm_delroute,fib_delroute,fib_table_delete,fib_remove_alias,fib_release_info,fib_notify,rtmsg_fib,call_fib_entry_notifiers,netlink_broadcast_filtered"
FUNCS_IPV4_ALL="$FUNCS_IPV4_INSTALL,$FUNCS_IPV4_DELETE,netlink_unicast,netlink_broadcast,netlink_ack"

case "$FUNCS" in
  ipv4_install) FUNCS="$FUNCS_IPV4_INSTALL" ;;
  ipv4_update|ipv4) FUNCS="$FUNCS_IPV4_UPDATE" ;;
  ipv4_delete) FUNCS="$FUNCS_IPV4_DELETE" ;;
  ipv4_all) FUNCS="$FUNCS_IPV4_ALL" ;;
esac

dedup_csv_list() {
  local input="$1"
  local out=""
  declare -A seen=()
  IFS=',' read -r -a items <<<"$input"
  for it in "${items[@]}"; do
    it="${it// }"
    [[ -z "$it" ]] && continue
    if [[ -z "${seen[$it]:-}" ]]; then
      seen["$it"]=1
      if [[ -z "$out" ]]; then
        out="$it"
      else
        out="$out,$it"
      fi
    fi
  done
  echo "$out"
}

FUNCS="$(dedup_csv_list "$FUNCS")"

if ! [[ "$DURATION_SEC" =~ ^[0-9]+$ ]]; then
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
        if (( ${#t} > 15 )); then
          t="${t:0:15}"
        fi
        target_cond="$target_cond || comm == \"$t\""
      else
        echo "非法 TARGET: $t" >&2
        exit 3
      fi
    fi
  done
fi

mkdir -p "$OUT_DIR"

tmp="$(mktemp -d /tmp/rtnl-mutex-cs-breakdown.XXXXXX)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

cmd_bin="/usr/bin/true"
if [[ ! -x "$cmd_bin" ]]; then
  cmd_bin="/bin/true"
fi
MAX_SYMS_PER_BASE="${MAX_SYMS_PER_BASE:-20}"
ENABLE_HIST="${ENABLE_HIST:-0}"

rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
if [[ -z "$rtnl_mutex_sym" ]]; then
  echo "无法在 /proc/kallsyms 中解析 rtnl_mutex 符号" >&2
  exit 4
fi

symbols_csv="$OUT_DIR/symbols.csv"
summary_csv="$OUT_DIR/summary.csv"
hist_csv="$OUT_DIR/hist.csv"
raw="$OUT_DIR/raw.txt"
BT_CHILD_PID=0
STOP_REQUESTED=0

request_stop() {
  STOP_REQUESTED=1
  if [[ "${BT_CHILD_PID:-0}" =~ ^[0-9]+$ ]] && (( BT_CHILD_PID > 0 )); then
    kill -INT "$BT_CHILD_PID" 2>/dev/null || true
  fi
}

trap request_stop INT TERM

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
declare -a probe_kinds=()

probe_list_has_exact() {
  local kind="$1"
  local name="$2"
  bpftrace -l "${kind}:${name}" 2>/dev/null | grep -Eq "^${kind}:[^:]+:${name}$"
}

have_exact_kfunc_pair() {
  local name="$1"
  probe_list_has_exact kfunc "$name" && probe_list_has_exact kretfunc "$name"
}

IFS=',' read -r -a fn_list <<<"$FUNCS"
for base in "${fn_list[@]}"; do
  base="${base// }"
  [[ -z "$base" ]] && continue
  if have_exact_kfunc_pair "$base"; then
    syms_by_base["$base"]+="${base}"$'\n'
    bases+=("$base")
    actuals+=("$base")
    probe_kinds+=("kfunc")
    status["$base|$base"]="candidate"
    continue
  fi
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
    probe_kinds+=("kprobe")
    status["$base|$sym"]="candidate"
  done
done

write_symbols_csv() {
  : >"$symbols_csv"
  echo "base,actual,status" >"$symbols_csv"
  echo "rtnl_mutex,$rtnl_mutex_sym,ok" >>"$symbols_csv"
  declare -A ok_sym=()
  for i in "${!bases[@]}"; do
    ok_sym["${bases[$i]}|${actuals[$i]}"]=1
  done
  for base in "${fn_list[@]}"; do
    base="${base// }"
    [[ -z "$base" ]] && continue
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
  echo "未解析到任何可加载的目标函数探针 (FUNCS=$FUNCS)" >&2
  exit 5
fi

bt="$tmp/rtnl_mutex_cs_breakdown.bt"
bpf_err="$OUT_DIR/bpftrace.err"
bt_copy="$OUT_DIR/program.bt"
mutex_entry1_kind="kprobe"
mutex_entry2_kind="kprobe"
mutex_unlock_kind="kprobe"
if have_exact_kfunc_pair "__mutex_lock"; then
  mutex_entry1_kind="kfunc"
fi
if have_exact_kfunc_pair "mutex_lock"; then
  mutex_entry2_kind="kfunc"
fi
if probe_list_has_exact kfunc "mutex_unlock"; then
  mutex_unlock_kind="kfunc"
fi

generate_bt() {
  {
  echo 'BEGIN {'
  echo '  printf("RTNL_MUTEX_CS_BREAKDOWN_START\n");'
  echo "  printf(\"duration_sec=${DURATION_SEC}\\n\");"
  echo "  printf(\"targets=${TARGETS}\\n\");"
  echo "  printf(\"sym_rtnl_mutex=${rtnl_mutex_sym}\\n\");"
  echo '  printf("CNT_HDR,func,count,sum_ns,avg_ns,min_ns,max_ns\n");'
  echo '}'
  echo ''
  if [[ "$mutex_entry1_kind" == "kfunc" ]]; then
      echo "kfunc:__mutex_lock /args->lock == kaddr(\"${rtnl_mutex_sym}\") && (${target_cond}) && @mw_s[tid] == 0/ {"
  else
    echo "kprobe:__mutex_lock /arg0 == kaddr(\"${rtnl_mutex_sym}\") && (${target_cond}) && @mw_s[tid] == 0/ {"
  fi
  echo '  @mw_s[tid] = nsecs;'
  echo '  @mw_src[tid] = 1;'
  echo '}'
  echo ''
  if [[ "$mutex_entry2_kind" == "kfunc" ]]; then
      echo "kfunc:mutex_lock /args->lock == kaddr(\"${rtnl_mutex_sym}\") && (${target_cond}) && @mw_s[tid] == 0/ {"
  else
    echo "kprobe:mutex_lock /arg0 == kaddr(\"${rtnl_mutex_sym}\") && (${target_cond}) && @mw_s[tid] == 0/ {"
  fi
  echo '  @mw_s[tid] = nsecs;'
  echo '  @mw_src[tid] = 2;'
  echo '}'
  echo ''
  if [[ "$mutex_entry1_kind" == "kfunc" ]]; then
    echo 'kretfunc:__mutex_lock /@mw_src[tid] == 1/ {'
  else
    echo 'kretprobe:__mutex_lock /@mw_src[tid] == 1/ {'
  fi
  echo '  $d = (uint64)(nsecs - @mw_s[tid]);'
  echo '  delete(@mw_s[tid]); delete(@mw_src[tid]);'
  echo '  @rtnl_mutex_wait_cnt = @rtnl_mutex_wait_cnt + 1;'
  echo '  @rtnl_mutex_wait_sum_ns = @rtnl_mutex_wait_sum_ns + $d;'
  echo '  @hold[tid] = 1;'
  echo '}'
  echo ''
  if [[ "$mutex_entry2_kind" == "kfunc" ]]; then
    echo 'kretfunc:mutex_lock /@mw_src[tid] == 2/ {'
  else
    echo 'kretprobe:mutex_lock /@mw_src[tid] == 2/ {'
  fi
  echo '  $d = (uint64)(nsecs - @mw_s[tid]);'
  echo '  delete(@mw_s[tid]); delete(@mw_src[tid]);'
  echo '  @rtnl_mutex_wait_cnt = @rtnl_mutex_wait_cnt + 1;'
  echo '  @rtnl_mutex_wait_sum_ns = @rtnl_mutex_wait_sum_ns + $d;'
  echo '  @hold[tid] = 1;'
  echo '}'
  echo ''
  if [[ "$mutex_unlock_kind" == "kfunc" ]]; then
      echo "kfunc:mutex_unlock /args->lock == kaddr(\"${rtnl_mutex_sym}\") && @hold[tid] && (${target_cond})/ {"
  else
    echo "kprobe:mutex_unlock /arg0 == kaddr(\"${rtnl_mutex_sym}\") && @hold[tid] && (${target_cond})/ {"
  fi
  echo '  delete(@hold[tid]);'
  echo '  delete(@mw_s[tid]);'
  echo '  delete(@mw_src[tid]);'
  echo '}'
  echo ''

  for i in "${!bases[@]}"; do
    base="${bases[$i]}"
    sym="${actuals[$i]}"
    probe_kind="${probe_kinds[$i]}"
    if [[ "$probe_kind" == "kfunc" ]]; then
      echo "kfunc:${sym} /@hold[tid] && (${target_cond})/ {"
    else
      echo "kprobe:${sym} /@hold[tid] && (${target_cond})/ {"
    fi
    echo "  @depth[tid,\"${base}\"] = @depth[tid,\"${base}\"] + 1;"
    echo "  @st[tid,\"${base}\",@depth[tid,\"${base}\"]] = nsecs;"
    echo '}'
    echo ''
    if [[ "$probe_kind" == "kfunc" ]]; then
      echo "kretfunc:${sym} /@depth[tid,\"${base}\"] > 0/ {"
    else
      echo "kretprobe:${sym} /@depth[tid,\"${base}\"] > 0/ {"
    fi
    echo "  \$lvl = @depth[tid,\"${base}\"];"
    echo "  \$t0 = @st[tid,\"${base}\",\$lvl];"
    echo '  $d = (uint64)(nsecs - $t0);'
    echo "    @cnt[\"${base}\"] = @cnt[\"${base}\"] + 1;"
    echo "    @sum_ns[\"${base}\"] = @sum_ns[\"${base}\"] + \$d;"
    echo "    if (@cnt[\"${base}\"] == 1 || \$d < @min_ns[\"${base}\"]) { @min_ns[\"${base}\"] = \$d; }"
    echo "    if (@cnt[\"${base}\"] == 1 || \$d > @max_ns[\"${base}\"]) { @max_ns[\"${base}\"] = \$d; }"
    if [[ "$ENABLE_HIST" == "1" ]]; then
      echo "    @hist[\"${base}\"] = hist(\$d);"
    fi
    echo '  delete(@st[tid,"'"${base}"'", $lvl]);'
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
  if [[ "$ENABLE_HIST" == "1" ]]; then
    echo '  printf("HIST_MAP\n"); print(@hist);'
  fi
  echo '  printf("RTNL_MUTEX_CS_BREAKDOWN_END\n");'
  echo '  clear(@mw_s); clear(@mw_src); clear(@hold); clear(@st); clear(@depth);'
  echo '  clear(@rtnl_mutex_wait_cnt); clear(@rtnl_mutex_wait_sum_ns);'
  if [[ "$ENABLE_HIST" == "1" ]]; then
    echo '  clear(@cnt); clear(@sum_ns); clear(@min_ns); clear(@max_ns); clear(@hist);'
  else
    echo '  clear(@cnt); clear(@sum_ns); clear(@min_ns); clear(@max_ns);'
  fi
  echo '}'
  } >"$bt"
}

prune_bad_probe_once() {
  local err_file="$1"
  local bad_sym
  bad_sym="$(sed -nE 's/^ERROR: Error loading program: k(ret)?probe:([^ ]+).*/\2/p' "$err_file" | head -n1 || true)"
  if [[ -z "$bad_sym" ]]; then
    bad_sym="$(sed -nE 's/^ERROR: Error loading program: k(ret)?func:([^ ]+).*/\2/p' "$err_file" | head -n1 || true)"
  fi
  [[ -z "$bad_sym" ]] && return 1

  new_bases=()
  new_actuals=()
  new_probe_kinds=()
  for i in "${!bases[@]}"; do
    b="${bases[$i]}"
    s="${actuals[$i]}"
    if [[ "$s" == "$bad_sym" ]]; then
      status["$b|$s"]="load_fail"
    else
      new_bases+=("$b")
      new_actuals+=("$s")
      new_probe_kinds+=("${probe_kinds[$i]}")
    fi
  done
  bases=("${new_bases[@]}")
  actuals=("${new_actuals[@]}")
  probe_kinds=("${new_probe_kinds[@]}")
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
        echo "所有目标函数探针均无法加载，请调整 FUNCS 列表" >&2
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
  stop_grace_sec="${STOP_GRACE_SEC:-15}"
  hard_timeout_sec="${HARD_TIMEOUT_SEC:-$((attach_timeout + DURATION_SEC + 60))}"
  start_seen=0
  stop_sent=0
  launch_sec="$SECONDS"
  start_sec=0
  timed_out=0

  coproc BT_PROC { exec bpftrace -q "$bt" 2>"$bpf_err"; }
  bt_pid="${BT_PROC_PID:-0}"
  bt_fd="${BT_PROC[0]:-}"
  BT_CHILD_PID="$bt_pid"

  close_bt_fd() {
    [[ -n "$bt_fd" ]] || return 0
    eval "exec ${bt_fd}<&-"
  }

  wait_bt_with_timeout() {
    local timeout_sec="$1"
    local end_sec=$((SECONDS + timeout_sec))
    while kill -0 "$bt_pid" 2>/dev/null; do
      if (( SECONDS >= end_sec )); then
        return 1
      fi
      sleep 1
    done
    set +e
    wait "$bt_pid"
    rc=$?
    set -e
    return 0
  }

  while true; do
    if [[ -n "$bt_fd" ]] && IFS= read -r -t 1 line <&"$bt_fd"; then
      printf '%s\n' "$line" | tee -a "$raw"

      if [[ "$start_seen" -eq 0 && "$line" == "RTNL_MUTEX_CS_BREAKDOWN_START" ]]; then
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

    if [[ "$STOP_REQUESTED" -eq 1 && "$stop_sent" -eq 0 ]]; then
      kill -INT "$bt_pid" 2>/dev/null || true
      stop_sent=1
    fi

    if [[ "$DURATION_SEC" -gt 0 && "$start_seen" -eq 1 && "$stop_sent" -eq 0 && $((SECONDS - start_sec)) -ge "$DURATION_SEC" ]]; then
      kill -INT "$bt_pid" 2>/dev/null || true
      stop_sent=1
    fi

    if (( SECONDS - launch_sec >= hard_timeout_sec )); then
      timed_out=1
      echo "BREAKDOWN_TIMEOUT phase=$([[ "$start_seen" -eq 1 ]] && echo capture || echo attach) hard_timeout_sec=${hard_timeout_sec}" | tee -a "$raw" >&2
      break
    fi
  done

  rc=0
  if kill -0 "$bt_pid" 2>/dev/null; then
    kill -INT "$bt_pid" 2>/dev/null || true
    if ! wait_bt_with_timeout "$stop_grace_sec"; then
      kill -TERM "$bt_pid" 2>/dev/null || true
      if ! wait_bt_with_timeout "$stop_grace_sec"; then
        kill -KILL "$bt_pid" 2>/dev/null || true
        if ! wait_bt_with_timeout 3; then
          close_bt_fd
          echo "bpftrace 未在停止宽限内退出，跳过 wait 以避免脚本挂死: pid=$bt_pid" >&2
          return 124
        fi
      fi
    fi
  else
    set +e
    wait "$bt_pid"
    rc=$?
    set -e
  fi

  if [[ "$start_seen" -eq 0 ]]; then
    sed -n '1,120p' "$bpf_err" >&2 || true
    echo "stderr: $bpf_err" >&2
    echo "bt: $bt_copy" >&2
    echo "未在 ${attach_timeout}s 内完成 attach（未看到 START），可能探针过多或系统繁忙" >&2
    return 7
  fi

  if [[ "$timed_out" -eq 1 ]]; then
    echo "breakdown 超过硬超时 ${hard_timeout_sec}s，已中止当前采样" >&2
    return 124
  fi

  if [[ "$rc" -ne 0 ]]; then
    sed -n '1,120p' "$bpf_err" >&2 || true
    echo "stderr: $bpf_err" >&2
    echo "bt: $bt_copy" >&2
    return "$rc"
  fi
  BT_CHILD_PID=0
  return 0
}

echo "OUT_DIR=$OUT_DIR"
echo "DURATION_SEC=$DURATION_SEC TARGETS=$TARGETS"
echo "BT=$bt"

validate_and_prune
run_capture || exit $?
write_symbols_csv

python3 - "$raw" "$summary_csv" "$hist_csv" <<'PY'
import csv
import re
import sys

raw_path, summary_path, hist_path = sys.argv[1:4]
text = open(raw_path, "r", encoding="utf-8", errors="replace").read().splitlines()

counts = {}
sums = {}
mins = {}
maxs = {}
hist_rows = []
current_hist = None

kv_re = re.compile(r'^@(cnt|sum_ns|min_ns|max_ns)\[(?:"([^"]+)"|([^\]]+))\]:\s*([0-9]+)\s*$')
hist_start_re = re.compile(r'^@hist\[(?:"([^"]+)"|([^\]]+))\]:\s*$')
hist_bin_re = re.compile(r'^\[([0-9]+),\s*([0-9]+)([\)\]])\]\s+([0-9]+)')
hist_open_re = re.compile(r'^\[([0-9]+),\s*\.[^\)]*\)\s+([0-9]+)')

for line in text:
    m = kv_re.match(line.strip())
    if m:
        kind = m.group(1)
        key = m.group(2) or m.group(3)
        val = int(m.group(4))
        if kind == "cnt":
            counts[key] = val
        elif kind == "sum_ns":
            sums[key] = val
        elif kind == "min_ns":
            mins[key] = val
        elif kind == "max_ns":
            maxs[key] = val
        continue

    m = hist_start_re.match(line.strip())
    if m:
        current_hist = m.group(1) or m.group(2)
        continue

    if current_hist and line.startswith("@"):
        current_hist = None
        continue

    if current_hist:
        s = line.strip()
        m = hist_bin_re.match(s)
        if m:
            lo = int(m.group(1))
            hi = int(m.group(2))
            close = m.group(3)
            count = int(m.group(4))
            if close == ")":
                hi -= 1
            hist_rows.append((current_hist, lo, hi, count))
            continue
        m = hist_open_re.match(s)
        if m:
            lo = int(m.group(1))
            count = int(m.group(2))
            hist_rows.append((current_hist, lo, -1, count))
            continue

with open(summary_path, "w", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow(["func", "count", "sum_ns", "avg_ns", "min_ns", "max_ns"])
    rows = []
    for func, count in counts.items():
        total = sums.get(func, 0)
        avg = total / count if count > 0 else 0
        rows.append((func, count, total, avg, mins.get(func, 0), maxs.get(func, 0)))
    rows.sort(key=lambda item: item[2], reverse=True)
    writer.writerows(rows)

with open(hist_path, "w", encoding="utf-8", newline="") as fh:
    writer = csv.writer(fh)
    writer.writerow(["func", "range_lo_ns", "range_hi_ns", "count"])
    writer.writerows(hist_rows)
PY

exit "$rc"
