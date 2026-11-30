#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_rtnl_mutex_acquirers_by_activity.sh [DURATION_SEC] [THRESHOLD_US] [OUT_DIR] [TARGETS] [STATE_FILE]
  sudo ./run_rtnl_mutex_acquirers_by_activity.sh --check [STATE_FILE]

参数:
  DURATION_SEC   采样时长(秒), 默认 30
  THRESHOLD_US   定义“争用事件”的阈值(仅统计 >= 阈值的 wait)，默认 1000
  OUT_DIR        输出目录, 默认 /tmp/rtnl_mutex_acquirers_<timestamp>
  TARGETS        逗号分隔 comm/pid；也可用 all 表示不过滤, 默认 all
  STATE_FILE     sharp_inject_routes.sh 的 --state-file 路径, 默认 /tmp/sharp_inject_routes.state

说明:
  - 活跃容器集合来自: ${STATE_FILE}.targets (sharp_inject_routes.sh install 会写入)
  - 归类规则:
      role=active   当前进程 netns inode 在活跃集合
      role=inactive 当前进程 netns inode 在非活跃集合(同一批容器中排除活跃)
      role=other    其它进程/容器

输出:
  OUT_DIR/raw.txt
  OUT_DIR/targets.csv
  OUT_DIR/summary_role.csv
  OUT_DIR/by_comm.csv
  OUT_DIR/by_netns.csv
  OUT_DIR/wait_log2_hist.csv

环境变量(与 sharp_inject_routes.sh 对齐):
  FPM_LABEL_KEY     默认 fpm
  FPM_LABEL_VALUE   默认 enabled
  NAME_FILTER       默认 ^S1_1$
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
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
if ! command -v docker >/dev/null 2>&1; then
  echo "未安装 docker (用于容器 netns 归类)" >&2
  exit 2
fi

STATE_FILE_DEFAULT="/tmp/sharp_inject_routes.state"

if [[ "${1:-}" == "--check" ]]; then
  state_file="${2:-$STATE_FILE_DEFAULT}"
  state_targets_file="${state_file}.targets"
  echo "bpftrace: $(bpftrace --version 2>/dev/null | head -n1 || true)"
  echo "kernel: $(uname -r)"
  echo -n "kallsyms:rtnl_mutex "
  rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
  [[ -n "$rtnl_mutex_sym" ]] && echo "OK ($rtnl_mutex_sym)" || echo MISS
  echo -n "kallsyms:__mutex_lock "
  grep -qw "__mutex_lock" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
  echo -n "state_file "
  [[ -f "$state_file" ]] && echo "OK ($state_file)" || echo "MISS ($state_file)"
  echo -n "state_targets_file "
  [[ -f "$state_targets_file" ]] && echo "OK ($state_targets_file)" || echo "MISS ($state_targets_file)"
  exit 0
fi

DURATION_SEC="${1:-30}"
THRESHOLD_US="${2:-1000}"
OUT_DIR="${3:-/tmp/rtnl_mutex_acquirers_$(date +%Y%m%d_%H%M%S)}"
TARGETS="${4:-all}"
STATE_FILE="${5:-$STATE_FILE_DEFAULT}"

if ! [[ "$DURATION_SEC" =~ ^[0-9]+$ ]] || [[ "$DURATION_SEC" -le 0 ]]; then
  echo "非法 DURATION_SEC: $DURATION_SEC" >&2
  exit 3
fi
if ! [[ "$THRESHOLD_US" =~ ^[0-9]+$ ]]; then
  echo "非法 THRESHOLD_US: $THRESHOLD_US" >&2
  exit 3
fi
if [[ -z "$STATE_FILE" || ${STATE_FILE:0:1} != "/" ]]; then
  echo "STATE_FILE 必须是绝对路径: $STATE_FILE" >&2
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
tmp="$(mktemp -d /tmp/rtnl-mutex-acquirers.XXXXXX)"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

rtnl_mutex_sym="$(awk '$3 ~ /^rtnl_mutex/ {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
if [[ -z "$rtnl_mutex_sym" ]]; then
  echo "无法在 /proc/kallsyms 中解析 rtnl_mutex 符号" >&2
  exit 4
fi

LK=${FPM_LABEL_KEY:-fpm}
LV=${FPM_LABEL_VALUE:-enabled}
name_regex=${NAME_FILTER:-'^S1_1$'}

state_targets_file="${STATE_FILE}.targets"

read_names_file() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print $0 }
  ' "$f" | sort -u
}

declare -A ACTIVE_NAME_SET=()
mapfile -t ACTIVE_NAMES < <(read_names_file "$state_targets_file")
for n in "${ACTIVE_NAMES[@]}"; do
  [[ -z "$n" ]] && continue
  ACTIVE_NAME_SET[$n]=1
done

get_candidate_names() {
  local names
  names="$(docker ps --format '{{.Names}}' -f "label=${LK}=${LV}" -f "name=${name_regex}" 2>/dev/null || true)"
  if [[ -z ${names// } ]]; then
    names="$(docker ps --format '{{.Names}}' -f "name=${name_regex}" 2>/dev/null || true)"
  fi
  printf '%s\n' "$names" | awk 'NF' | sort -u
}

declare -A CAND_SET=()
mapfile -t CANDIDATES < <(get_candidate_names)
for n in "${CANDIDATES[@]}"; do
  [[ -z "$n" ]] && continue
  CAND_SET[$n]=1
done
for n in "${ACTIVE_NAMES[@]}"; do
  [[ -z "$n" ]] && continue
  CAND_SET[$n]=1
done

declare -a ALL_NAMES=()
for n in "${!CAND_SET[@]}"; do
  ALL_NAMES+=("$n")
done
IFS=$'\n' ALL_NAMES=($(printf '%s\n' "${ALL_NAMES[@]}" | sort -u)); unset IFS

declare -A PID_MAP=()
declare -A NS_MAP=()

if [[ ${#ALL_NAMES[@]} -gt 0 ]]; then
  while read -r name pid; do
    [[ -z "$name" ]] && continue
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    [[ "$pid" -gt 0 ]] || continue
    PID_MAP[$name]=$pid
  done < <(docker inspect --format '{{.Name}} {{.State.Pid}}' "${ALL_NAMES[@]}" 2>/dev/null | sed 's|^/||')
fi

netns_inum_of_pid() {
  local pid="$1"
  local link=""
  link="$(readlink "/proc/${pid}/ns/net" 2>/dev/null || true)"
  [[ -n "$link" ]] || return 1
  sed -nE 's/.*\[(0|[1-9][0-9]*)\]$/\1/p' <<<"$link"
}

declare -A ACTIVE_NS_SET=()
declare -A INACTIVE_NS_SET=()

for name in "${!PID_MAP[@]}"; do
  pid="${PID_MAP[$name]}"
  ns_inum="$(netns_inum_of_pid "$pid" || true)"
  [[ -n "$ns_inum" ]] || continue
  NS_MAP[$name]="$ns_inum"
  if [[ -n ${ACTIVE_NAME_SET[$name]+x} ]]; then
    ACTIVE_NS_SET[$ns_inum]=1
  else
    INACTIVE_NS_SET[$ns_inum]=1
  fi
done

targets_csv="$OUT_DIR/targets.csv"
{
  echo "name,role,pid,netns_inum"
  for name in "${!PID_MAP[@]}"; do
    pid="${PID_MAP[$name]}"
    ns_inum="${NS_MAP[$name]:-}"
    [[ -n "$ns_inum" ]] || continue
    if [[ -n ${ACTIVE_NAME_SET[$name]+x} ]]; then
      role="active"
    else
      role="inactive"
    fi
    echo "$name,$role,$pid,$ns_inum"
  done | sort
} >"$targets_csv"

thresh_ns=$((THRESHOLD_US * 1000))

bt="$tmp/rtnl_mutex_acquirers_by_activity.bt"
{
  echo '#include <linux/nsproxy.h>'
  echo '#include <net/net_namespace.h>'
  echo ''
  echo 'BEGIN {'
  echo '  printf("RTNL_MUTEX_ACQUIRERS_BY_ACTIVITY_START\n");'
  echo "  printf(\"duration_sec=${DURATION_SEC} threshold_us=${THRESHOLD_US}\\n\");"
  echo "  printf(\"targets=${TARGETS}\\n\");"
  echo "  printf(\"state_file=${STATE_FILE}\\n\");"
  echo "  printf(\"state_targets_file=${state_targets_file}\\n\");"
  echo "  printf(\"label_key=${LK} label_value=${LV} name_regex=${name_regex}\\n\");"
  echo "  printf(\"sym_rtnl_mutex=${rtnl_mutex_sym}\\n\");"
  echo "  printf(\"active_netns=${#ACTIVE_NS_SET[@]} inactive_netns=${#INACTIVE_NS_SET[@]}\\n\");"
  for ns in "${!ACTIVE_NS_SET[@]}"; do
    echo "  @active_ns[${ns}] = 1;"
  done
  for ns in "${!INACTIVE_NS_SET[@]}"; do
    echo "  @inactive_ns[${ns}] = 1;"
  done
  echo '}'
  echo ''
  echo "kprobe:__mutex_lock /arg0 == kaddr(\"${rtnl_mutex_sym}\") && (${target_cond})/ {"
  echo '  @s[tid] = (uint64)nsecs;'
  echo '  $task = (struct task_struct *)curtask;'
  echo '  $netns = $task->nsproxy->net_ns;'
  echo '  @ns_inum[tid] = (uint64)$netns->ns.inum;'
  echo '}'
  echo ''
  echo 'kretprobe:__mutex_lock /@s[tid]/ {'
  echo '  $d = (uint64)(nsecs - @s[tid]);'
  echo '  $ns = (uint64)@ns_inum[tid];'
  echo '  $role = (uint64)0;'
  echo '  if (@active_ns[$ns]) { $role = 1; }'
  echo '  else if (@inactive_ns[$ns]) { $role = 2; }'
  echo ''
  echo '  @tot_cnt_role[$role] = @tot_cnt_role[$role] + 1;'
  echo '  @tot_sum_ns_role[$role] = @tot_sum_ns_role[$role] + $d;'
  echo '  @acq_cnt_role_comm[$role, comm] = count();'
  echo '  @wait_sum_us_role_comm[$role, comm] = sum($d / 1000);'
  echo '  @acq_cnt_role_ns[$role, $ns] = count();'
  echo '  @wait_sum_us_role_ns[$role, $ns] = sum($d / 1000);'
  echo ''
  echo '  @wait_hist_all = hist($d);'
  echo '  if ($role == 1) { @wait_hist_active = hist($d); }'
  echo '  else if ($role == 2) { @wait_hist_inactive = hist($d); }'
  echo '  else { @wait_hist_other = hist($d); }'
  echo ''
  echo '  if ($d >= (uint64)'"${thresh_ns}"') {'
  echo '    @cont_cnt_role[$role] = @cont_cnt_role[$role] + 1;'
  echo '    @cont_sum_ns_role[$role] = @cont_sum_ns_role[$role] + $d;'
  echo '    @cont_cnt_role_comm[$role, comm] = count();'
  echo '    @cont_sum_us_role_comm[$role, comm] = sum($d / 1000);'
  echo '    @cont_cnt_role_ns[$role, $ns] = count();'
  echo '    @cont_sum_us_role_ns[$role, $ns] = sum($d / 1000);'
  echo '  }'
  echo ''
  echo '  delete(@s[tid]);'
  echo '  delete(@ns_inum[tid]);'
  echo '}'
  echo ''
  echo 'END {'
  echo '  printf("MAP_TOT_CNT_ROLE\n"); print(@tot_cnt_role);'
  echo '  printf("MAP_TOT_SUM_NS_ROLE\n"); print(@tot_sum_ns_role);'
  echo '  printf("MAP_CONT_CNT_ROLE\n"); print(@cont_cnt_role);'
  echo '  printf("MAP_CONT_SUM_NS_ROLE\n"); print(@cont_sum_ns_role);'
  echo ''
  echo '  printf("MAP_ACQ_CNT_ROLE_COMM\n"); print(@acq_cnt_role_comm, 200);'
  echo '  printf("MAP_WAIT_SUM_US_ROLE_COMM\n"); print(@wait_sum_us_role_comm, 200);'
  echo '  printf("MAP_CONT_CNT_ROLE_COMM\n"); print(@cont_cnt_role_comm, 200);'
  echo '  printf("MAP_CONT_SUM_US_ROLE_COMM\n"); print(@cont_sum_us_role_comm, 200);'
  echo ''
  echo '  printf("MAP_ACQ_CNT_ROLE_NS\n"); print(@acq_cnt_role_ns, 200);'
  echo '  printf("MAP_WAIT_SUM_US_ROLE_NS\n"); print(@wait_sum_us_role_ns, 200);'
  echo '  printf("MAP_CONT_CNT_ROLE_NS\n"); print(@cont_cnt_role_ns, 200);'
  echo '  printf("MAP_CONT_SUM_US_ROLE_NS\n"); print(@cont_sum_us_role_ns, 200);'
  echo ''
  echo '  printf("HIST_ALL\n"); print(@wait_hist_all);'
  echo '  printf("HIST_ACTIVE\n"); print(@wait_hist_active);'
  echo '  printf("HIST_INACTIVE\n"); print(@wait_hist_inactive);'
  echo '  printf("HIST_OTHER\n"); print(@wait_hist_other);'
  echo '  printf("RTNL_MUTEX_ACQUIRERS_BY_ACTIVITY_END\n");'
  echo '  clear(@active_ns); clear(@inactive_ns);'
  echo '  clear(@s); clear(@ns_inum);'
  echo '  clear(@tot_cnt_role); clear(@tot_sum_ns_role); clear(@cont_cnt_role); clear(@cont_sum_ns_role);'
  echo '  clear(@acq_cnt_role_comm); clear(@wait_sum_us_role_comm); clear(@cont_cnt_role_comm); clear(@cont_sum_us_role_comm);'
  echo '  clear(@acq_cnt_role_ns); clear(@wait_sum_us_role_ns); clear(@cont_cnt_role_ns); clear(@cont_sum_us_role_ns);'
  echo '  clear(@wait_hist_all); clear(@wait_hist_active); clear(@wait_hist_inactive); clear(@wait_hist_other);'
  echo '}'
} >"$bt"

raw="$OUT_DIR/raw.txt"
summary_role="$OUT_DIR/summary_role.csv"
by_comm="$OUT_DIR/by_comm.csv"
by_netns="$OUT_DIR/by_netns.csv"
hist="$OUT_DIR/wait_log2_hist.csv"

echo "OUT_DIR=$OUT_DIR"
echo "DURATION_SEC=$DURATION_SEC THRESHOLD_US=$THRESHOLD_US TARGETS=$TARGETS"
echo "STATE_FILE=$STATE_FILE"
echo "BT=$bt"

set +o pipefail
timeout -s INT "${DURATION_SEC}" bpftrace -q "$bt" | tee "$raw"
rc="${PIPESTATUS[0]:-0}"
set -o pipefail
if [[ "$rc" -eq 124 ]]; then
  rc=0
fi

awk -v OFS=',' '
function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
function role_name(r) {
  if (r == 1) return "active"
  if (r == 2) return "inactive"
  return "other"
}
function parse_map_line(line,   m, k, v) {
  line = trim(line)
  if (match(line, /^@\[([^]]+)\]:[ \t]*(-?[0-9]+)/, m)) {
    k = trim(m[1])
    v = m[2] + 0
    return k SUBSEP v
  }
  return ""
}
BEGIN {
  section = ""
}
/^MAP_TOT_CNT_ROLE$/ { section="tot_cnt_role"; next }
/^MAP_TOT_SUM_NS_ROLE$/ { section="tot_sum_role"; next }
/^MAP_CONT_CNT_ROLE$/ { section="cont_cnt_role"; next }
/^MAP_CONT_SUM_NS_ROLE$/ { section="cont_sum_role"; next }
/^MAP_ACQ_CNT_ROLE_COMM$/ { section="acq_cnt_comm"; next }
/^MAP_WAIT_SUM_US_ROLE_COMM$/ { section="wait_sum_comm"; next }
/^MAP_CONT_CNT_ROLE_COMM$/ { section="cont_cnt_comm"; next }
/^MAP_CONT_SUM_US_ROLE_COMM$/ { section="cont_sum_comm"; next }
/^MAP_ACQ_CNT_ROLE_NS$/ { section="acq_cnt_ns"; next }
/^MAP_WAIT_SUM_US_ROLE_NS$/ { section="wait_sum_ns"; next }
/^MAP_CONT_CNT_ROLE_NS$/ { section="cont_cnt_ns"; next }
/^MAP_CONT_SUM_US_ROLE_NS$/ { section="cont_sum_ns"; next }

section != "" && $0 ~ /^@\[/ {
  out = parse_map_line($0)
  if (out == "") next
  split(out, parts, SUBSEP)
  key = parts[1]
  val = parts[2] + 0

  if (section ~ /_role$/) {
    gsub(/[ \t]/, "", key)
    if (section == "tot_cnt_role") tot_cnt_role[key] = val
    else if (section == "tot_sum_role") tot_sum_role[key] = val
    else if (section == "cont_cnt_role") cont_cnt_role[key] = val
    else if (section == "cont_sum_role") cont_sum_role[key] = val
    next
  }

  n = split(key, a, /,[ \t]*/)
  role = trim(a[1]) + 0
  k2 = trim(a[2])
  gsub(/^"|"$/, "", k2)
  mapk = role SUBSEP k2

  if (section == "acq_cnt_comm") acq_cnt_comm[mapk] = val
  else if (section == "wait_sum_comm") wait_sum_comm[mapk] = val
  else if (section == "cont_cnt_comm") cont_cnt_comm[mapk] = val
  else if (section == "cont_sum_comm") cont_sum_comm[mapk] = val
  else if (section == "acq_cnt_ns") acq_cnt_ns[mapk] = val
  else if (section == "wait_sum_ns") wait_sum_ns[mapk] = val
  else if (section == "cont_cnt_ns") cont_cnt_ns[mapk] = val
  else if (section == "cont_sum_ns") cont_sum_ns[mapk] = val
}

END {
  print "role,tot_cnt,tot_sum_ns,tot_avg_ns,cont_cnt,cont_sum_ns,cont_avg_ns,cont_ratio_cnt,cont_ratio_sum" > "'"$summary_role"'"
  for (r in tot_cnt_role) {
    tot_cnt = tot_cnt_role[r] + 0
    tot_sum = tot_sum_role[r] + 0
    cont_cnt = cont_cnt_role[r] + 0
    cont_sum = cont_sum_role[r] + 0
    tot_avg = (tot_cnt > 0 ? tot_sum / tot_cnt : 0)
    cont_avg = (cont_cnt > 0 ? cont_sum / cont_cnt : 0)
    ratio_cnt = (tot_cnt > 0 ? cont_cnt / tot_cnt : 0)
    ratio_sum = (tot_sum > 0 ? cont_sum / tot_sum : 0)
    print role_name(r), tot_cnt, tot_sum, tot_avg, cont_cnt, cont_sum, cont_avg, ratio_cnt, ratio_sum >> "'"$summary_role"'"
  }

  print "role,comm,acq_cnt,wait_sum_us,wait_avg_us,cont_cnt,cont_sum_us,cont_avg_us" > "'"$by_comm"'"
  for (k in acq_cnt_comm) {
    split(k, p, SUBSEP)
    role = p[1] + 0
    comm = p[2]
    acq = acq_cnt_comm[k] + 0
    wsum = wait_sum_comm[k] + 0
    wavg = (acq > 0 ? wsum / acq : 0)
    ccnt = cont_cnt_comm[k] + 0
    csum = cont_sum_comm[k] + 0
    cavg = (ccnt > 0 ? csum / ccnt : 0)
    print role_name(role), comm, acq, wsum, wavg, ccnt, csum, cavg >> "'"$by_comm"'"
  }

  print "role,netns_inum,acq_cnt,wait_sum_us,wait_avg_us,cont_cnt,cont_sum_us,cont_avg_us" > "'"$by_netns"'"
  for (k in acq_cnt_ns) {
    split(k, p, SUBSEP)
    role = p[1] + 0
    ns = p[2] + 0
    acq = acq_cnt_ns[k] + 0
    wsum = wait_sum_ns[k] + 0
    wavg = (acq > 0 ? wsum / acq : 0)
    ccnt = cont_cnt_ns[k] + 0
    csum = cont_sum_ns[k] + 0
    cavg = (ccnt > 0 ? csum / ccnt : 0)
    print role_name(role), ns, acq, wsum, wavg, ccnt, csum, cavg >> "'"$by_netns"'"
  }
}
' "$raw"

{ head -n1 "$summary_role"; tail -n+2 "$summary_role" | sort -t',' -k1,1; } >"${summary_role}.tmp" && mv -f "${summary_role}.tmp" "$summary_role"
{ head -n1 "$by_comm"; tail -n+2 "$by_comm" | sort -t',' -k7,7nr -k3,3nr -k2,2; } >"${by_comm}.tmp" && mv -f "${by_comm}.tmp" "$by_comm"
{ head -n1 "$by_netns"; tail -n+2 "$by_netns" | sort -t',' -k7,7nr -k3,3nr -k2,2n; } >"${by_netns}.tmp" && mv -f "${by_netns}.tmp" "$by_netns"

awk -v OFS=',' '
function trim(s) { sub(/^[ \t\r\n]+/, "", s); sub(/[ \t\r\n]+$/, "", s); return s }
BEGIN {
  print "kind,range_lo_ns,range_hi_ns,count"
  mode=""
}
/^HIST_ALL$/ { mode="all"; next }
/^HIST_ACTIVE$/ { mode="active"; next }
/^HIST_INACTIVE$/ { mode="inactive"; next }
/^HIST_OTHER$/ { mode="other"; next }
/^RTNL_MUTEX_ACQUIRERS_BY_ACTIVITY_END$/ { mode=""; next }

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
