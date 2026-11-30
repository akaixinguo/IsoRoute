#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run.sh [OUT_DIR] [TARGETS] [CONTEND_US] [ROUTES_INSTALLED] [DURATION_SEC]
  sudo ./run.sh --check

参数:
  OUT_DIR           输出目录, 默认 /tmp/rtnl_mutex_paper_<timestamp>
  TARGETS           逗号分隔 comm/pid；也可用 all 表示不过滤, 默认 all
  CONTEND_US        定义“发生竞争”的 wait 阈值(微秒), 默认 1
  ROUTES_INSTALLED  成功安装路由数 R，用于 per_route 指标；默认 0(不计算 per_route)
  DURATION_SEC      采样时长(秒), 默认 0(一直跑到 Ctrl+C)

输出:
  OUT_DIR/raw.txt
  OUT_DIR/program.bt
  OUT_DIR/summary.csv
  OUT_DIR/wait_log2_hist_us.csv
  OUT_DIR/hold_log2_hist_us.csv
  OUT_DIR/top_stacks.csv
  OUT_DIR/by_proc.csv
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
  echo -n "kallsyms:rtnl_mutex "
  awk '$3 ~ /^rtnl_mutex/ {found=1; print "OK ("$3")"; exit} END{ if(!found) print "MISS" }' /proc/kallsyms 2>/dev/null || true
  echo -n "kallsyms:__mutex_lock "
  awk '$3=="__mutex_lock" {found=1; print "OK ("$3")"; exit} END{ if(!found) print "MISS" }' /proc/kallsyms 2>/dev/null || true
  echo -n "kallsyms:mutex_unlock "
  awk '$3=="mutex_unlock" {found=1; print "OK ("$3")"; exit} END{ if(!found) print "MISS" }' /proc/kallsyms 2>/dev/null || true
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

OUT_DIR="${1:-/tmp/rtnl_mutex_paper_$(date +%Y%m%d_%H%M%S)}"
TARGETS="${2:-all}"
CONTEND_US="${3:-1}"
ROUTES_INSTALLED="${4:-0}"
DURATION_SEC="${5:-0}"

if ! [[ "$CONTEND_US" =~ ^[0-9]+$ ]]; then
  echo "非法 CONTEND_US: $CONTEND_US" >&2
  exit 3
fi
if ! [[ "$ROUTES_INSTALLED" =~ ^[0-9]+$ ]]; then
  echo "非法 ROUTES_INSTALLED: $ROUTES_INSTALLED" >&2
  exit 3
fi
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
        target_cond="$target_cond || comm == \"$t\""
      else
        echo "非法 TARGET: $t" >&2
        exit 3
      fi
    fi
  done
fi

mkdir -p "$OUT_DIR"
tmp="$(mktemp -d /tmp/rtnl-mutex-paper.XXXXXX)"
runner_pid=""
tee_pid=""
fifo=""
cleanup() {
  if [[ -n "${runner_pid:-}" ]] && kill -0 "$runner_pid" 2>/dev/null; then
    kill -INT "$runner_pid" 2>/dev/null || true
    wait "$runner_pid" 2>/dev/null || true
  fi
  if [[ -n "${tee_pid:-}" ]] && kill -0 "$tee_pid" 2>/dev/null; then
    kill -TERM "$tee_pid" 2>/dev/null || true
    wait "$tee_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

bt="$tmp/program.bt"
bt_copy="$OUT_DIR/program.bt"
raw="$OUT_DIR/raw.txt"
summary="$OUT_DIR/summary.csv"
wait_hist="$OUT_DIR/wait_log2_hist_us.csv"
hold_hist="$OUT_DIR/hold_log2_hist_us.csv"
top_stacks="$OUT_DIR/top_stacks.csv"
by_proc="$OUT_DIR/by_proc.csv"

contend_ns=$((CONTEND_US * 1000))

rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
if [[ -z "$rtnl_mutex_sym" ]]; then
  echo "无法在 /proc/kallsyms 中解析 rtnl_mutex 符号" >&2
  exit 4
fi

cat >"$bt" <<EOF
BEGIN {
  @t0 = nsecs;
  printf("RTNL_MUTEX_PAPER_METRICS_START\\n");
  printf("targets=${TARGETS} contend_us=${CONTEND_US} routes_installed=${ROUTES_INSTALLED} duration_sec=${DURATION_SEC}\\n");
  printf("TOTAL_HDR,t0_ns,t1_ns,acq_total,contended_total,wait_total_ns,wait_max_ns,hold_total_ns,hold_max_ns\\n");
  printf("TS_HDR,t_ns,acq,cont,wait_ns,hold_ns\\n");
}

kprobe:__mutex_lock /arg0 == kaddr("${rtnl_mutex_sym}") && (${target_cond}) && @mw_s[tid] == 0/ {
  @mw_s[tid] = nsecs;
  @mw_stack[tid] = kstack();
  @mw_pid[tid] = pid;
  @mw_comm[tid] = comm;
}

kretprobe:__mutex_lock /@mw_s[tid]/ {
  \$wait = (uint64)(nsecs - @mw_s[tid]);
  delete(@mw_s[tid]);

  @acq_total = @acq_total + 1;
  @sec_acq = @sec_acq + 1;
  @wait_total_ns = @wait_total_ns + \$wait;
  @sec_wait_ns = @sec_wait_ns + \$wait;
  if (@acq_total == 1 || \$wait > @wait_max_ns) { @wait_max_ns = \$wait; }
  @wait_hist = hist(\$wait / 1000);
  @wait_sum_by_stack[@mw_stack[tid]] = sum(\$wait);
  @wait_cnt_by_stack[@mw_stack[tid]] = count();
  @wait_sum_by_proc[@mw_pid[tid], @mw_comm[tid]] = sum(\$wait);
  @wait_cnt_by_proc[@mw_pid[tid], @mw_comm[tid]] = count();
  if (\$wait >= (uint64)${contend_ns}) { @contended_total = @contended_total + 1; @sec_cont = @sec_cont + 1; }

  @hold_start[tid] = nsecs;
  @stack[tid] = @mw_stack[tid];
  @pid_[tid] = @mw_pid[tid];
  @comm_[tid] = @mw_comm[tid];
  delete(@mw_stack[tid]);
  delete(@mw_pid[tid]);
  delete(@mw_comm[tid]);
}

kprobe:mutex_unlock /arg0 == kaddr("${rtnl_mutex_sym}") && @hold_start[tid]/ {
  \$hold = (uint64)(nsecs - @hold_start[tid]);
  delete(@hold_start[tid]);

  @hold_total_cnt = @hold_total_cnt + 1;
  @hold_total_ns = @hold_total_ns + \$hold;
  @sec_hold_ns = @sec_hold_ns + \$hold;
  if (@hold_total_cnt == 1 || \$hold > @hold_max_ns) { @hold_max_ns = \$hold; }
  @hold_hist = hist(\$hold / 1000);
  @hold_sum_by_stack[@stack[tid]] = sum(\$hold);
  @hold_cnt_by_stack[@stack[tid]] = count();
  @hold_sum_by_proc[@pid_[tid], @comm_[tid]] = sum(\$hold);
  @hold_cnt_by_proc[@pid_[tid], @comm_[tid]] = count();

  delete(@stack[tid]);
  delete(@pid_[tid]);
  delete(@comm_[tid]);
}

interval:s:1 {
  printf("TS,%llu,%llu,%llu,%llu,%llu\\n", nsecs, @sec_acq, @sec_cont, @sec_wait_ns, @sec_hold_ns);
  clear(@sec_acq); clear(@sec_cont); clear(@sec_wait_ns); clear(@sec_hold_ns);
}

END {
  printf("TOTAL,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu\\n",
    @t0, nsecs,
    @acq_total, @contended_total,
    @wait_total_ns, @wait_max_ns,
    @hold_total_ns, @hold_max_ns
  );
  printf("WAIT_HIST\\n"); print(@wait_hist);
  printf("HOLD_HIST\\n"); print(@hold_hist);
  printf("WAIT_STACK_SUM_NS\\n"); print(@wait_sum_by_stack);
  printf("WAIT_STACK_CNT\\n"); print(@wait_cnt_by_stack);
  printf("HOLD_STACK_SUM_NS\\n"); print(@hold_sum_by_stack);
  printf("HOLD_STACK_CNT\\n"); print(@hold_cnt_by_stack);
  printf("WAIT_PROC_SUM_NS\\n"); print(@wait_sum_by_proc);
  printf("WAIT_PROC_CNT\\n"); print(@wait_cnt_by_proc);
  printf("HOLD_PROC_SUM_NS\\n"); print(@hold_sum_by_proc);
  printf("HOLD_PROC_CNT\\n"); print(@hold_cnt_by_proc);
  printf("RTNL_MUTEX_PAPER_METRICS_END\\n");
}
EOF

cp -f "$bt" "$bt_copy"

echo "OUT_DIR=$OUT_DIR"
echo "TARGETS=$TARGETS CONTEND_US=$CONTEND_US ROUTES_INSTALLED=$ROUTES_INSTALLED DURATION_SEC=$DURATION_SEC"

set +o pipefail
fifo="$tmp/out.fifo"
mkfifo "$fifo"
tee "$raw" <"$fifo" &
tee_pid="$!"
if [[ "$DURATION_SEC" -gt 0 ]]; then
  timeout -s INT "$DURATION_SEC" bpftrace -q "$bt" >"$fifo" &
else
  bpftrace -q "$bt" >"$fifo" &
fi
runner_pid="$!"

stop_run() {
  if [[ -n "${runner_pid:-}" ]] && kill -0 "$runner_pid" 2>/dev/null; then
    kill -INT "$runner_pid" 2>/dev/null || true
  fi
}
trap stop_run INT TERM

rc=0
wait "$runner_pid" || rc="$?"
wait "$tee_pid" 2>/dev/null || true
trap - INT TERM

set -o pipefail
if [[ "$rc" -eq 124 ]]; then
  rc=0
fi

awk -v OFS=',' '
function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
BEGIN { print "kind,range_lo_us,range_hi_us,count"; mode="" }
/^WAIT_HIST$/ { mode="wait"; next }
/^HOLD_HIST$/ { mode="hold"; next }
/^WAIT_STACK_SUM_NS$/ { mode=""; next }
/^RTNL_MUTEX_PAPER_METRICS_END$/ { mode=""; next }
mode != "" {
  line = trim($0)
  if (line == "" || line ~ /^@/ || line ~ /^\\|/ || line ~ /^-+$/) next
  if (match(line, /^\\[([0-9]+),[ \t]*([0-9]+)\\)[ \t]+([0-9]+)/, m)) {
    print mode, m[1]+0, (m[2]+0)-1, m[3]+0
    next
  }
  if (match(line, /^\\[([0-9]+),[ \t]*([0-9]+)\\][ \t]+([0-9]+)/, m2)) {
    print mode, m2[1]+0, m2[2]+0, m2[3]+0
    next
  }
  if (match(line, /^\\[([0-9]+),[ \t]*\\.[^\\]]*\\)[ \t]+([0-9]+)/, m3)) {
    print mode, m3[1]+0, -1, m3[2]+0
    next
  }
}
' "$raw" >"$tmp/hist.csv" || true

awk -F',' 'BEGIN{OFS=","} NR==1{next} $1=="wait"{print $1,$2,$3,$4}' "$tmp/hist.csv" | { echo "range_lo_us,range_hi_us,count"; sort -t',' -k1,1n; } >"$wait_hist" || true
awk -F',' 'BEGIN{OFS=","} NR==1{next} $1=="hold"{print $1,$2,$3,$4}' "$tmp/hist.csv" | { echo "range_lo_us,range_hi_us,count"; sort -t',' -k1,1n; } >"$hold_hist" || true

quantile_from_hist() {
  local csv="$1"
  local q="$2"
  awk -F',' -v Q="$q" '
  BEGIN { total=0 }
  NR==1 { next }
  { lo=$1+0; hi=$2+0; c=$3+0; total+=c; rows[NR]=lo","hi","c }
  END {
    if (total<=0) { print "-1"; exit }
    target = total * Q
    cum=0
    for (i=2; i<=NR; i++) {
      split(rows[i], f, ",")
      lo=f[1]+0; hi=f[2]+0; c=f[3]+0
      if (c<=0) continue
      cum += c
      if (cum >= target) {
        if (hi >= 0) print hi
        else print lo
        exit
      }
    }
    split(rows[NR], g, ",")
    if ((g[2]+0) >= 0) print g[2]+0
    else print g[1]+0
  }' "$csv"
}

wait_p50_us="$(quantile_from_hist "$wait_hist" 0.50)"
wait_p95_us="$(quantile_from_hist "$wait_hist" 0.95)"
wait_p99_us="$(quantile_from_hist "$wait_hist" 0.99)"
hold_p50_us="$(quantile_from_hist "$hold_hist" 0.50)"
hold_p95_us="$(quantile_from_hist "$hold_hist" 0.95)"
hold_p99_us="$(quantile_from_hist "$hold_hist" 0.99)"

awk -F',' -v OFS=',' \
  -v TGTS="$TARGETS" -v CUS="$CONTEND_US" -v R="$ROUTES_INSTALLED" \
  -v WP50="$wait_p50_us" -v WP95="$wait_p95_us" -v WP99="$wait_p99_us" \
  -v HP50="$hold_p50_us" -v HP95="$hold_p95_us" -v HP99="$hold_p99_us" '
BEGIN {
  print "targets,contend_us,routes_installed,window_ns,window_sec,acq_total,contended_total,contend_ratio,wait_total_ns,wait_avg_ns,wait_p50_ns,wait_p95_ns,wait_p99_ns,wait_max_ns,hold_total_ns,hold_avg_ns,hold_p50_ns,hold_p95_ns,hold_p99_ns,hold_max_ns,lock_util,avg_waiters,wait_per_route_ns,hold_per_route_ns,acq_per_route"
}
$1=="TOTAL"{
  t0=$2+0; t1=$3+0;
  acq=$4+0; cont=$5+0;
  wsum=$6+0; wmax=$7+0;
  hsum=$8+0; hmax=$9+0;
  Tns=(t1>t0? t1-t0 : 0);
  Tsec=(Tns>0? Tns/1000000000.0 : 0);
  wr=(acq>0? wsum/acq : 0);
  hr=(acq>0? hsum/acq : 0);
  cr=(acq>0? cont/acq : 0);
  lock_util=(Tns>0? hsum/Tns : 0);
  avg_waiters=(Tns>0? wsum/Tns : 0);
  wp50=(WP50>=0? WP50*1000 : -1);
  wp95=(WP95>=0? WP95*1000 : -1);
  wp99=(WP99>=0? WP99*1000 : -1);
  hp50=(HP50>=0? HP50*1000 : -1);
  hp95=(HP95>=0? HP95*1000 : -1);
  hp99=(HP99>=0? HP99*1000 : -1);
  if (R>0) {
    wpr=wsum/R;
    hpr=hsum/R;
    apr=acq/R;
  } else {
    wpr=""; hpr=""; apr="";
  }
  print TGTS,CUS,R,Tns,Tsec,acq,cont,cr,wsum,wr,wp50,wp95,wp99,wmax,hsum,hr,hp50,hp95,hp99,hmax,lock_util,avg_waiters,wpr,hpr,apr
}' "$raw" >"$summary" || true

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
  if (n >= 2 && parts[1] ~ /^rtnl_lock(\+|$)/) return parts[2]
  if (n >= 2 && parts[1] ~ /^__mutex_lock(\+|$)/) return parts[2]
  if (n >= 1) return parts[1]
  return ""
}
BEGIN {
  section = ""
  in_entry = 0
  nframes = 0
  print "kind,count,sum_ns,avg_ns,share,hotspot,stack_folded"
}
/^WAIT_STACK_SUM_NS$/ { section="wait_sum"; next }
/^WAIT_STACK_CNT$/    { section="wait_cnt"; next }
/^HOLD_STACK_SUM_NS$/ { section="hold_sum"; next }
/^HOLD_STACK_CNT$/    { section="hold_cnt"; next }
/^WAIT_PROC_SUM_NS$/  { section=""; next }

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
  wait_total = 0
  hold_total = 0
  for (k in sum) {
    split(k, parts, "|")
    sec = parts[1]
    if (sec == "wait_sum") wait_total += sum[k]
    else if (sec == "hold_sum") hold_total += sum[k]
  }
  for (k in sum) {
    split(k, parts, "|")
    sec = parts[1]
    folded = parts[2]
    kind = ""
    total = 0
    if (sec == "wait_sum") { kind="wait"; total=wait_total }
    else if (sec == "hold_sum") { kind="hold"; total=hold_total }
    else continue
    cnt_key = sec
    sub(/_sum$/, "_cnt", cnt_key)
    cnt_val = cnt[cnt_key "|" folded] + 0
    sum_val = sum[k] + 0
    avg_ns = (cnt_val > 0 ? sum_val / cnt_val : 0)
    share = (total > 0 ? sum_val / total : 0)
    hotspot = hotspot_from_folded(folded)
    printf "%s,%d,%.0f,%.0f,%.6f,%s,%s\n", kind, cnt_val, sum_val, avg_ns, share, hotspot, folded
  }
}
' "$raw" >"$tmp/top_stacks.tmp.csv" || true

{ head -n1 "$tmp/top_stacks.tmp.csv"; tail -n+2 "$tmp/top_stacks.tmp.csv" | sort -t',' -k3,3nr; } >"$top_stacks" || true

awk -F': ' -v OFS=',' '
BEGIN { section=""; print "kind,pid,comm,count,sum_ns,avg_ns,share" }
/^WAIT_PROC_SUM_NS$/ { section="wait_sum"; next }
/^WAIT_PROC_CNT$/    { section="wait_cnt"; next }
/^HOLD_PROC_SUM_NS$/ { section="hold_sum"; next }
/^HOLD_PROC_CNT$/    { section="hold_cnt"; next }
/^RTNL_MUTEX_PAPER_METRICS_END$/ { section=""; next }
section != "" && $0 ~ /^@/ {
  if (match($0, /^\@[^\[]+\[([0-9]+),[ \t]*([^\]]+)\]:[ \t]*([0-9]+)/, m)) {
    pid = m[1] + 0
    comm = m[2]
    val = m[3] + 0
    key = section "|" pid "|" comm
    if (section ~ /_sum$/) sum[key] = val
    else cnt[key] = val
  }
}
END {
  wait_total=0
  hold_total=0
  for (k in sum) {
    split(k, p, "|")
    if (p[1]=="wait_sum") wait_total += sum[k]
    else if (p[1]=="hold_sum") hold_total += sum[k]
  }
  for (k in sum) {
    split(k, p, "|")
    sec=p[1]; pid=p[2]; comm=p[3]
    kind=""; total=0
    if (sec=="wait_sum") { kind="wait"; total=wait_total }
    else if (sec=="hold_sum") { kind="hold"; total=hold_total }
    else continue
    cnt_key=sec; sub(/_sum$/, "_cnt", cnt_key)
    c = cnt[cnt_key "|" pid "|" comm] + 0
    s = sum[k] + 0
    avg = (c>0 ? s/c : 0)
    share = (total>0 ? s/total : 0)
    print kind,pid,comm,c,s,avg,share
  }
}
' "$raw" >"$tmp/by_proc.tmp.csv" || true

{ head -n1 "$tmp/by_proc.tmp.csv"; tail -n+2 "$tmp/by_proc.tmp.csv" | sort -t',' -k5,5nr; } >"$by_proc" || true

exit "$rc"
