#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_rtnl_mutex_contention_metrics.sh [DURATION_SEC] [THRESHOLD_US] [OUT_DIR] [TARGETS]
  sudo ./run_rtnl_mutex_contention_metrics.sh --check

参数:
  DURATION_SEC   采样时长(秒), 默认 30
  THRESHOLD_US   定义“争用事件”的阈值(仅统计 >= 阈值的 wait)，默认 1000
  OUT_DIR        输出目录, 默认 /tmp/rtnl_mutex_metrics_<timestamp>
  TARGETS        逗号分隔 comm/pid；也可用 all 表示不过滤, 默认 all

输出:
  OUT_DIR/raw.txt
  OUT_DIR/summary.csv
  OUT_DIR/timeseries.csv
  OUT_DIR/wait_log2_hist.csv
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
  rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
  if [[ -n "$rtnl_mutex_sym" ]]; then
    echo "OK ($rtnl_mutex_sym)"
  else
    echo MISS
  fi
  echo -n "kallsyms:__mutex_lock "
  grep -qw "__mutex_lock" /proc/kallsyms 2>/dev/null && echo OK || echo MISS

  echo -n "bpftrace:hist() "
  if timeout 3 bpftrace -q -e 'BEGIN { @h = hist(1); print(@h); exit(); }' >/dev/null 2>&1; then
    echo OK
  else
    echo FAIL
  fi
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
OUT_DIR="${3:-/tmp/rtnl_mutex_metrics_$(date +%Y%m%d_%H%M%S)}"
TARGETS="${4:-all}"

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
tmp="$(mktemp -d /tmp/rtnl-mutex-metrics.XXXXXX)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
if [[ -z "$rtnl_mutex_sym" ]]; then
  echo "无法在 /proc/kallsyms 中解析 rtnl_mutex 符号" >&2
  exit 4
fi

thresh_ns=$((THRESHOLD_US * 1000))

bt="$tmp/rtnl_mutex_metrics.bt"
cat >"$bt" <<EOF
BEGIN {
  printf("RTNL_MUTEX_METRICS_START\\n");
  printf("duration_sec=${DURATION_SEC} threshold_us=${THRESHOLD_US}\\n");
  printf("targets=${TARGETS}\\n");
  printf("sym_rtnl_mutex=${rtnl_mutex_sym}\\n");
  printf("TS_HDR,t_nsec,tot_cnt,tot_sum_ns,cont_cnt,cont_sum_ns\\n");
  printf("TOTAL_HDR,tot_cnt,tot_sum_ns,tot_min_ns,tot_max_ns,cont_cnt,cont_sum_ns,cont_min_ns,cont_max_ns\\n");
}

kprobe:__mutex_lock /arg0 == kaddr("${rtnl_mutex_sym}") && (${target_cond})/ {
  @s[tid] = nsecs;
}

kretprobe:__mutex_lock /@s[tid]/ {
  \$d = (uint64)(nsecs - @s[tid]);
  delete(@s[tid]);

  @tot_cnt = @tot_cnt + 1;
  @tot_sum_ns = @tot_sum_ns + \$d;
  if (@tot_cnt == 1 || \$d < @tot_min_ns) { @tot_min_ns = \$d; }
  if (@tot_cnt == 1 || \$d > @tot_max_ns) { @tot_max_ns = \$d; }
  @tot_hist = hist(\$d);

  @sec_tot_cnt = @sec_tot_cnt + 1;
  @sec_tot_sum_ns = @sec_tot_sum_ns + \$d;

  if (\$d >= (uint64)${thresh_ns}) {
    @cont_cnt = @cont_cnt + 1;
    @cont_sum_ns = @cont_sum_ns + \$d;
    if (@cont_cnt == 1 || \$d < @cont_min_ns) { @cont_min_ns = \$d; }
    if (@cont_cnt == 1 || \$d > @cont_max_ns) { @cont_max_ns = \$d; }
    @cont_hist = hist(\$d);
    @sec_cont_cnt = @sec_cont_cnt + 1;
    @sec_cont_sum_ns = @sec_cont_sum_ns + \$d;
  }
}

interval:s:1 {
  printf("TS,%llu,%llu,%llu,%llu,%llu\\n", nsecs, @sec_tot_cnt, @sec_tot_sum_ns, @sec_cont_cnt, @sec_cont_sum_ns);
  clear(@sec_tot_cnt); clear(@sec_tot_sum_ns);
  clear(@sec_cont_cnt); clear(@sec_cont_sum_ns);
}

END {
  printf("TOTAL,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%llu\\n",
    @tot_cnt, @tot_sum_ns, @tot_min_ns, @tot_max_ns,
    @cont_cnt, @cont_sum_ns, @cont_min_ns, @cont_max_ns
  );
  printf("TOT_HIST\\n"); print(@tot_hist);
  printf("CONT_HIST\\n"); print(@cont_hist);
  printf("RTNL_MUTEX_METRICS_END\\n");
}
EOF

raw="$OUT_DIR/raw.txt"
summary="$OUT_DIR/summary.csv"
ts_csv="$OUT_DIR/timeseries.csv"
hist="$OUT_DIR/wait_log2_hist.csv"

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

awk -F',' 'BEGIN{OFS=","; print "t_nsec,tot_cnt,tot_sum_ns,cont_cnt,cont_sum_ns"} $1=="TS"{print $2,$3,$4,$5,$6}' "$raw" >"$ts_csv" || true

awk -F',' -v OFS=',' -v D="$DURATION_SEC" -v THU="$THRESHOLD_US" -v TGT="$TARGETS" -v SYM="$rtnl_mutex_sym" '
BEGIN { print "duration_sec,threshold_us,targets,rtnl_mutex_sym,tot_cnt,tot_sum_ns,tot_avg_ns,tot_min_ns,tot_max_ns,tot_rate_per_sec,cont_cnt,cont_sum_ns,cont_avg_ns,cont_min_ns,cont_max_ns,cont_rate_per_sec,cont_ratio_cnt,cont_ratio_sum" }
$1=="TOTAL"{
  tot_cnt=$2+0; tot_sum=$3+0; tot_min=$4+0; tot_max=$5+0;
  cont_cnt=$6+0; cont_sum=$7+0; cont_min=$8+0; cont_max=$9+0;
  tot_avg=(tot_cnt>0?tot_sum/tot_cnt:0);
  cont_avg=(cont_cnt>0?cont_sum/cont_cnt:0);
  tot_rate=(D>0?tot_cnt/D:0);
  cont_rate=(D>0?cont_cnt/D:0);
  cont_ratio_cnt=(tot_cnt>0?cont_cnt/tot_cnt:0);
  cont_ratio_sum=(tot_sum>0?cont_sum/tot_sum:0);
  print D,THU,TGT,SYM,tot_cnt,tot_sum,tot_avg,tot_min,tot_max,tot_rate,cont_cnt,cont_sum,cont_avg,cont_min,cont_max,cont_rate,cont_ratio_cnt,cont_ratio_sum;
}' "$raw" >"$summary" || true

awk -v OFS=',' '
function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
BEGIN {
  print "kind,range_lo_ns,range_hi_ns,count"
  mode=""
}
/^TOT_HIST$/ { mode="total"; next }
/^CONT_HIST$/ { mode="contended"; next }
/^RTNL_MUTEX_METRICS_END$/ { mode=""; next }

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
' "$raw" | { head -n1; tail -n+2 | sort -t',' -k1,1 -k2,2n; } >"$hist" || true

exit "$rc"
