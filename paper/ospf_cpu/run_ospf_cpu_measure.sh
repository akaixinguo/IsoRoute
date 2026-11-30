#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_ospf_cpu_measure.sh [OUT_DIR] [MODE] [PROTO_OR_TARGET] [IDLE_MS] [MAX_SEC] [POST_IDLE_SEC] [CPU_INTERVAL_MS]
  sudo ./run_ospf_cpu_measure.sh --check

参数:
  OUT_DIR           输出目录, 默认 /tmp/ospf_cpu_<timestamp>
  MODE              naive|fibypass
  PROTO_OR_TARGET   naive: 协议过滤(逗号分隔, bird|zebra|ospf|kernel|数字), 默认 zebra
                   fibypass: 逗号分隔 comm/pid, 默认 fpm-agent
  IDLE_MS           检测到 idle 超过该值则认为收敛结束, 默认 5000
  MAX_SEC           最大运行秒数(防卡死), 默认 180
  POST_IDLE_SEC     检测到 idle 后继续采集 CPU 的秒数, 默认 10
  CPU_INTERVAL_MS   CPU 采样周期毫秒, 默认 1000

输出:
  OUT_DIR/program.bt
  OUT_DIR/raw.txt
  OUT_DIR/bpftrace.err
  OUT_DIR/cpu.csv
  OUT_DIR/meta.csv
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
  echo -n "kprobe:fib_table_insert "
  grep -qw "fib_table_insert" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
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

OUT_DIR="${1:-/tmp/ospf_cpu_$(date +%Y%m%d_%H%M%S)}"
MODE="${2:-naive}"
PROTO_OR_TARGET="${3:-}"
IDLE_MS="${4:-5000}"
MAX_SEC="${5:-3600}"
POST_IDLE_SEC="${6:-10}"
CPU_INTERVAL_MS="${7:-1000}"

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
if ! [[ "$POST_IDLE_SEC" =~ ^[0-9]+$ ]] || [[ "$POST_IDLE_SEC" -lt 0 ]]; then
  echo "非法 POST_IDLE_SEC: $POST_IDLE_SEC" >&2
  exit 3
fi
if ! [[ "$CPU_INTERVAL_MS" =~ ^[0-9]+$ ]] || [[ "$CPU_INTERVAL_MS" -le 0 ]]; then
  echo "非法 CPU_INTERVAL_MS: $CPU_INTERVAL_MS" >&2
  exit 3
fi

mkdir -p "$OUT_DIR"

bt="$OUT_DIR/program.bt"
raw="$OUT_DIR/raw.txt"
err="$OUT_DIR/bpftrace.err"
cpu_csv="$OUT_DIR/cpu.csv"
meta="$OUT_DIR/meta.csv"

: >"$raw"
: >"$err"
: >"$cpu_csv"
: >"$meta"

now_mono_ns() {
  awk '{ printf "%.0f\n", $1 * 1000000000 }' /proc/uptime
}

start_cpu_sampler() {
  local interval_ms="$1" out="$2"
  printf 'ts_mono_ns,cpu_util_pct\n' >"$out"
  (
    local interval_sec
    interval_sec="$(awk -v ms="$interval_ms" 'BEGIN { printf "%.3f", ms/1000.0 }')"
    local prev_total=0 prev_idle=0 init=0
    while :; do
      local line u n s i w irq soft steal guest guest_nice
      IFS= read -r line </proc/stat 2>/dev/null || line=""
      read -r _ u n s i w irq soft steal guest guest_nice <<<"$line"
      if [[ -z "${u:-}" || -z "${i:-}" ]]; then
        sleep 1
        continue
      fi
      local idle_all=$((i + w))
      local total=$((u + n + s + i + w + irq + soft + steal))
      local ts
      ts="$(now_mono_ns)"
      if [[ "$init" == "0" ]]; then
        prev_total="$total"
        prev_idle="$idle_all"
        init=1
      else
        local dt=$((total - prev_total))
        local di=$((idle_all - prev_idle))
        local util="0.0"
        if [[ "$dt" -gt 0 ]]; then
          util="$(awk -v dt="$dt" -v di="$di" 'BEGIN { printf "%.4f", (dt - di) * 100.0 / dt }')"
        fi
        printf '%s,%s\n' "$ts" "$util" >>"$out"
        prev_total="$total"
        prev_idle="$idle_all"
      fi
      sleep "$interval_sec"
    done
  ) &
  CPU_SAMPLER_PID=$!
}

build_bt_naive() {
  local proto="$1"
  local proto_cond="0"
  IFS=',' read -r -a protos <<<"$proto"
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

  cat >"$bt" <<BT
BEGIN
{
  @t0 = 0;
  @last = 0;
  @ok = 0;
  @err = 0;
  @idle_reached = 0;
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
}

interval:s:1
{
  if (@ok > 0) {
    \$idle_ms = (uint64)(((uint64)nsecs - (uint64)@last) / 1000000);
    printf("STAT,%llu,%llu,%llu\\n", (uint64)nsecs, (uint64)@ok, \$idle_ms);
    if (@idle_reached == 0 && \$idle_ms > (uint64)$IDLE_MS) {
      @idle_reached = (uint64)nsecs;
      printf("IDLE_REACHED,%llu,%llu,%llu\\n", (uint64)@idle_reached, (uint64)@last, \$idle_ms);
      exit();
    }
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
  printf("FINAL,%llu,%llu,%llu,%llu,%llu,%llu\\n", (uint64)@t0, (uint64)@last, (uint64)@ok, (uint64)@err, \$window_ms, (uint64)@idle_reached);
  printf("END\\n");
  clear(@t0); clear(@last); clear(@ok); clear(@err); clear(@idle_reached);
}
BT
}

build_bt_fibypass() {
  local target="$1"
  local target_cond="0"
  IFS=',' read -r -a targets <<<"$target"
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

  cat >"$bt" <<BT
BEGIN
{
  @t0 = 0;
  @last = 0;
  @ok = 0;
  @err = 0;
  @idle_reached = 0;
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
}

interval:s:1
{
  if (@ok > 0) {
    \$idle_ms = (uint64)(((uint64)nsecs - (uint64)@last) / 1000000);
    printf("STAT,%llu,%llu,%llu\\n", (uint64)nsecs, (uint64)@ok, \$idle_ms);
    if (@idle_reached == 0 && \$idle_ms > (uint64)$IDLE_MS) {
      @idle_reached = (uint64)nsecs;
      printf("IDLE_REACHED,%llu,%llu,%llu\\n", (uint64)@idle_reached, (uint64)@last, \$idle_ms);
      exit();
    }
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
  printf("FINAL,%llu,%llu,%llu,%llu,%llu,%llu\\n", (uint64)@t0, (uint64)@last, (uint64)@ok, (uint64)@err, \$window_ms, (uint64)@idle_reached);
  printf("END\\n");
  clear(@t0); clear(@last); clear(@ok); clear(@err); clear(@idle_reached); clear(@inflight_enter);
}
BT
}

case "$MODE" in
  naive)
    PROTO_OR_TARGET="${PROTO_OR_TARGET:-zebra}"
    build_bt_naive "$PROTO_OR_TARGET"
    ;;
  fibypass)
    PROTO_OR_TARGET="${PROTO_OR_TARGET:-fpm-agent}"
    build_bt_fibypass "$PROTO_OR_TARGET"
    ;;
  *)
    echo "非法 MODE: $MODE (需要 naive|fibypass)" >&2
    exit 3
    ;;
esac

CPU_SAMPLER_PID=""
start_cpu_sampler "$CPU_INTERVAL_MS" "$cpu_csv"
cpu_pid="${CPU_SAMPLER_PID:-}"
if ! [[ "${cpu_pid:-}" =~ ^[0-9]+$ ]]; then
  echo "启动 CPU 采样器失败" >&2
  exit 4
fi
trap 'kill "$cpu_pid" 2>/dev/null || true' EXIT

bpftrace -q "$bt" >"$raw" 2>>"$err" || true

idle_reached_ns="$(awk -F',' '$1=="IDLE_REACHED"{print $2; exit}' "$raw" 2>/dev/null || true)"
if [[ -n "${idle_reached_ns:-}" && "$POST_IDLE_SEC" -gt 0 ]]; then
  sleep "$POST_IDLE_SEC"
fi

kill "$cpu_pid" 2>/dev/null || true
wait "$cpu_pid" 2>/dev/null || true
trap - EXIT

kernel="$(uname -r 2>/dev/null || true)"
final_line="$(awk -F',' '$1=="FINAL"{print $0; exit}' "$raw" 2>/dev/null || true)"

t0_ns=""
last_ns=""
ok=""
err_cnt=""
window_ms=""
idle_final_ns=""
if [[ -n "${final_line:-}" ]]; then
  IFS=',' read -r _ t0_ns last_ns ok err_cnt window_ms idle_final_ns <<<"$final_line"
fi

cpu_avg_total="$(awk -F',' 'NR>1{sum+=$2; n++} END{ if(n>0) printf "%.4f", sum/n; else print "" }' "$cpu_csv" 2>/dev/null || true)"
cpu_samples="$(awk -F',' 'NR>1{n++} END{ print n+0 }' "$cpu_csv" 2>/dev/null || true)"
cpu_avg_install=""
if [[ -n "${t0_ns:-}" && -n "${last_ns:-}" ]]; then
  cpu_avg_install="$(awk -F',' -v t0="$t0_ns" -v t1="$last_ns" 'NR>1 && $1>=t0 && $1<=t1 {sum+=$2; n++} END{ if(n>0) printf "%.4f", sum/n; else print "" }' "$cpu_csv" 2>/dev/null || true)"
fi
cpu_avg_post_idle=""
if [[ -n "${idle_reached_ns:-}" && "$POST_IDLE_SEC" -gt 0 ]]; then
  post_end=$((idle_reached_ns + POST_IDLE_SEC * 1000000000))
  cpu_avg_post_idle="$(awk -F',' -v t0="$idle_reached_ns" -v t1="$post_end" 'NR>1 && $1>=t0 && $1<=t1 {sum+=$2; n++} END{ if(n>0) printf "%.4f", sum/n; else print "" }' "$cpu_csv" 2>/dev/null || true)"
fi

{
  printf 'key,value\n'
  printf 'mode,%s\n' "$MODE"
  if [[ "$MODE" == "naive" ]]; then
    printf 'proto,%s\n' "$PROTO_OR_TARGET"
  else
    printf 'target,%s\n' "$PROTO_OR_TARGET"
  fi
  printf 'idle_ms,%s\n' "$IDLE_MS"
  printf 'max_sec,%s\n' "$MAX_SEC"
  printf 'post_idle_sec,%s\n' "$POST_IDLE_SEC"
  printf 'cpu_interval_ms,%s\n' "$CPU_INTERVAL_MS"
  printf 'kernel,%s\n' "$kernel"
  printf 't0_ns,%s\n' "${t0_ns:-}"
  printf 'last_ns,%s\n' "${last_ns:-}"
  printf 'window_ms,%s\n' "${window_ms:-}"
  printf 'install_start_ns,%s\n' "${t0_ns:-}"
  printf 'install_last_event_ns,%s\n' "${last_ns:-}"
  printf 'converge_end_ns,%s\n' "${idle_reached_ns:-}"
  printf 'events_ok,%s\n' "${ok:-}"
  printf 'events_err,%s\n' "${err_cnt:-}"
  printf 'idle_reached_ns,%s\n' "${idle_reached_ns:-}"
  printf 'cpu_samples,%s\n' "${cpu_samples:-0}"
  printf 'cpu_avg_total_pct,%s\n' "${cpu_avg_total:-}"
  printf 'cpu_avg_install_pct,%s\n' "${cpu_avg_install:-}"
  printf 'cpu_avg_post_idle_pct,%s\n' "${cpu_avg_post_idle:-}"
} >"$meta"

printf 'out_dir=%s\n' "$OUT_DIR"
