#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  sharp_inject_routes.sh install|remove|stop|data [options]

Options:
  --count N           Number of /32 routes (default: 10000)
  --start A.B.C.D     Start IPv4 for /32 routes (default: 20.0.0.0)
  --nexthop E.F.G.H|auto  Nexthop IPv4 or "auto" to detect per-container gateway (default: 10.255.0.1)
  --table T           Optional zebra table id
  --instance I        Optional zapi instance id
  --jobs N            Parallelism (default: 16)
  --active-cpus LIST  CPU list for active containers zebra/dplane (enables binding)
  --inactive-cpus LIST CPU list for inactive containers zebra/dplane (enables binding)
  --no-bind           Skip CPU binding before route injection
  --bind-only         Only bind CPUs, do not run route injection
  --name-regex REGEX  Container name regex (default: ^S1_1$)
  --exclude-targets-file PATH  Exclude container names from file (default: /tmp/frr_stopped.targets)
  --no-exclude         Do not exclude containers via exclude-targets-file
  --clear-exclude      Clear exclude-targets-file before picking targets (no-op with --dry-run)
  --n-node N          Pick N containers from current targets (default: all)
  --pick MODE         Container pick mode: first|random (default: first)
  --seed N            Random seed (only with --pick random)
  --targets-file PATH Use exact container names from file (one per line)
  --save-targets PATH Save the final picked container names to file
  --state-file PATH   Save/load last route params (default: /tmp/sharp_inject_routes.state)
  --timeout SEC       Per-container vtysh timeout (default: 120)
  --dry-run           Print actions only
EOF
  exit 1
}

[[ $# -lt 1 ]] && usage
action=$1
shift
had_opts=$#

count=10000
start_ip="20.0.0.0"
nexthop="10.255.0.1"
table=""
instance=""
jobs=${JOBS:-16}
default_name_regex='^S1_1$'
name_regex=$default_name_regex
name_regex_source=default
if [[ -n "${NAME_FILTER+x}" ]]; then
  name_regex=$NAME_FILTER
  name_regex_source=env
fi
timeout_s=120
dry_run=0
no_bind=0
bind_only=0
n_node=""
pick_mode="first"
seed=""
targets_file=""
save_targets=""
state_file=${STATE_FILE:-/tmp/sharp_inject_routes.state}
state_targets_file="${state_file}.targets"
exclude_targets_file=${EXCLUDE_TARGETS_FILE:-/tmp/frr_stopped.targets}
no_exclude=0
clear_exclude=0
active_cpus=${ACTIVE_CPUS:-}
inactive_cpus=${INACTIVE_CPUS:-}
bind_enabled=0
if [[ -n "${active_cpus}" || -n "${inactive_cpus}" ]]; then
  bind_enabled=1
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --count) count=$2; shift 2;;
    --start) start_ip=$2; shift 2;;
    --nexthop) nexthop=$2; shift 2;;
    --table) table=$2; shift 2;;
    --instance) instance=$2; shift 2;;
    --jobs) jobs=$2; shift 2;;
    --name-regex) name_regex=$2; name_regex_source=cli; shift 2;;
    --n-node) n_node=$2; shift 2;;
    --pick) pick_mode=$2; shift 2;;
    --seed) seed=$2; shift 2;;
    --targets-file) targets_file=$2; shift 2;;
    --save-targets) save_targets=$2; shift 2;;
    --state-file) state_file=$2; shift 2;;
    --exclude-targets-file) exclude_targets_file=$2; shift 2;;
    --no-exclude) no_exclude=1; shift;;
    --clear-exclude) clear_exclude=1; shift;;
    --active-cpus) active_cpus=$2; bind_enabled=1; shift 2;;
    --inactive-cpus) inactive_cpus=$2; bind_enabled=1; shift 2;;
    --no-bind) no_bind=1; shift;;
    --bind-only) bind_only=1; shift;;
    --timeout) timeout_s=$2; shift 2;;
    --dry-run) dry_run=1; shift;;
    -h|--help) usage;;
    *) echo "Unknown arg: $1" >&2; usage;;
  esac
done

case "$action" in
  install|remove|stop|data) ;;
  *) usage ;;
esac

if [[ "$action" == "remove" && $had_opts -eq 0 && -f "$state_file" ]]; then
  while IFS='=' read -r k v; do
    [[ -z ${k// } ]] && continue
    case "$k" in
      start_ip) start_ip=$v;;
      count) count=$v;;
      table) table=$v;;
      instance) instance=$v;;
    esac
  done < <(awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print $0 }
  ' "$state_file")
  if [[ -z "$targets_file" && -f "$state_targets_file" ]]; then
    targets_file=$state_targets_file
  fi
fi

[[ "$count" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ "$jobs" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ "$timeout_s" =~ ^[0-9]+$ ]] || { echo "--timeout must be integer seconds" >&2; exit 1; }
[[ -z "$n_node" ]] || [[ "$n_node" =~ ^[0-9]+$ ]] || { echo "--n-node must be integer" >&2; exit 1; }
[[ -z "$seed" ]] || [[ "$seed" =~ ^[0-9]+$ ]] || { echo "--seed must be integer" >&2; exit 1; }
[[ -z "$seed" || "$pick_mode" == "random" ]] || { echo "--seed requires --pick random" >&2; exit 1; }
[[ -z "$targets_file" || -f "$targets_file" ]] || { echo "--targets-file not found: $targets_file" >&2; exit 1; }
[[ -z "$state_file" || ${state_file:0:1} == "/" ]] || { echo "--state-file must be absolute path" >&2; exit 1; }
[[ -z "$exclude_targets_file" || ${exclude_targets_file:0:1} == "/" ]] || { echo "--exclude-targets-file must be absolute path" >&2; exit 1; }
if [[ $bind_only -eq 1 && $bind_enabled -eq 0 ]]; then
  echo "--bind-only requires --active-cpus and --inactive-cpus" >&2
  exit 1
fi
if [[ $bind_enabled -eq 1 ]]; then
  [[ -n "$active_cpus" ]] || { echo "--active-cpus must be non-empty when binding is enabled" >&2; exit 1; }
  [[ -n "$inactive_cpus" ]] || { echo "--inactive-cpus must be non-empty when binding is enabled" >&2; exit 1; }
fi
case "$pick_mode" in
  first|random) ;;
  *) echo "--pick must be first|random" >&2; exit 1;;
esac
[[ -n "$table" ]] && [[ "$table" =~ ^[0-9]+$ ]] || true
[[ -n "$instance" ]] && [[ "$instance" =~ ^[0-9]+$ ]] || true

LK=${FPM_LABEL_KEY:-fpm}
LV=${FPM_LABEL_VALUE:-enabled}

D=(docker); [[ $(id -u) -ne 0 ]] && D=(sudo docker)
NSENTER=(nsenter); [[ $(id -u) -ne 0 ]] && NSENTER=(sudo nsenter)

get_targets() {
  local names
  names=$("${D[@]}" ps --format '{{.Names}}' \
    -f "label=${LK}=${LV}" -f "name=${name_regex}" 2>/dev/null) || true
  [[ -z ${names// } ]] && \
    names=$("${D[@]}" ps --format '{{.Names}}' -f "name=${name_regex}" 2>/dev/null) || true

  local -a list
  mapfile -t list < <(printf '%s\n' "$names" | awk 'NF' | sort -u)
  [[ ${#list[@]} -eq 0 ]] && return

  "${D[@]}" inspect --format '{{.Name}} {{.State.Pid}}' "${list[@]}" 2>/dev/null \
    | sed 's|^/||' | awk '$2 > 0 {print $1, $2}'
}

declare -A PID_MAP=()
declare -a ALL_TARGETS=()
declare -a TARGETS=()
declare -a INACTIVE_TARGETS=()

read_target_names() {
  if [[ -n "$targets_file" ]]; then
    awk '
      /^[[:space:]]*#/ { next }
      /^[[:space:]]*$/ { next }
      { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print $0 }
    ' "$targets_file" | sort -u
    return 0
  fi

  if [[ -n "$n_node" && "$name_regex_source" == "default" ]]; then
    name_regex='.*'
  fi
  get_targets | awk '{print $1}' | awk 'NF' | sort -u
}

mapfile -t CANDIDATES < <(read_target_names)
[[ ${#CANDIDATES[@]} -eq 0 ]] && { echo "No containers matched name-regex=$name_regex"; exit 1; }

while read -r name pid; do
  [[ -z $name ]] && continue
  PID_MAP[$name]=$pid
  ALL_TARGETS+=("$name")
done < <(
  "${D[@]}" inspect --format '{{.Name}} {{.State.Pid}}' "${CANDIDATES[@]}" 2>/dev/null \
    | sed 's|^/||' | awk '$2 > 0 {print $1, $2}'
)

[[ ${#ALL_TARGETS[@]} -eq 0 ]] && { echo "No containers matched name-regex=$name_regex"; exit 1; }

declare -A START_EPOCH=()
while read -r raw_name started_at; do
  [[ -z ${raw_name// } ]] && continue
  name=${raw_name#/}
  epoch=$(date -d "$started_at" +%s 2>/dev/null || echo 0)
  START_EPOCH[$name]=$epoch
done < <("${D[@]}" inspect --format '{{.Name}} {{.State.StartedAt}}' "${ALL_TARGETS[@]}" 2>/dev/null || true)

declare -A EXCLUDED=()
exclude_applied_count=0
exclude_ignored_stale=0
if [[ -n "$exclude_targets_file" && $clear_exclude -eq 1 && $dry_run -eq 0 ]]; then
  mkdir -p "$(dirname "$exclude_targets_file")" 2>/dev/null || true
  : > "$exclude_targets_file"
fi

if [[ $no_exclude -eq 0 && -n "$exclude_targets_file" && -f "$exclude_targets_file" ]]; then
  exclude_mtime_epoch=$(stat -c %Y "$exclude_targets_file" 2>/dev/null || echo 0)
  while IFS= read -r n; do
    [[ -z ${n// } ]] && continue
    EXCLUDED[$n]=1
  done < <(awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print $0 }
  ' "$exclude_targets_file")

  if (( exclude_mtime_epoch > 0 )); then
    for n in "${ALL_TARGETS[@]}"; do
      if [[ -z ${EXCLUDED[$n]+x} ]]; then
        continue
      fi
      start_epoch=${START_EPOCH[$n]:-0}
      if (( start_epoch > exclude_mtime_epoch )); then
        unset 'EXCLUDED[$n]'
        exclude_ignored_stale=$((exclude_ignored_stale + 1))
      fi
    done
  fi
fi

declare -a INJECT_CANDIDATES=()
for n in "${ALL_TARGETS[@]}"; do
  if [[ -n ${EXCLUDED[$n]+x} ]]; then
    exclude_applied_count=$((exclude_applied_count + 1))
    continue
  fi
  INJECT_CANDIDATES+=("$n")
done

TARGETS=("${INJECT_CANDIDATES[@]}")

if [[ -n "$n_node" ]]; then
  if (( n_node <= 0 )); then
    echo "--n-node must be >= 1" >&2
    exit 1
  fi

  total=${#TARGETS[@]}
  if (( n_node > total )); then
    if (( dry_run )); then
      echo "not enough running containers: need --n-node=$n_node, got $total after exclude (dry-run continues)" >&2
      if [[ $no_exclude -eq 0 && -n "$exclude_targets_file" ]]; then
        echo "exclude: file=$exclude_targets_file applied=$exclude_applied_count ignored_stale=$exclude_ignored_stale" >&2
      fi
      n_node=$total
    else
      echo "not enough running containers: need --n-node=$n_node, got $total after exclude" >&2
      if [[ $no_exclude -eq 0 && -n "$exclude_targets_file" ]]; then
        echo "exclude: file=$exclude_targets_file applied=$exclude_applied_count ignored_stale=$exclude_ignored_stale" >&2
      fi
      exit 1
    fi
  fi

  if (( n_node < total )); then
    declare -a PICKED=()
    if [[ "$pick_mode" == "random" ]]; then
      if [[ -z "$seed" ]] && command -v shuf >/dev/null 2>&1; then
        mapfile -t PICKED < <(printf '%s\n' "${TARGETS[@]}" | shuf -n "$n_node")
      else
        mapfile -t PICKED < <(printf '%s\n' "${TARGETS[@]}" | python3 -c '
import random
import sys

n = int(sys.argv[1])
seed_s = sys.argv[2] if len(sys.argv) > 2 else ""

items = [line.strip() for line in sys.stdin if line.strip()]
if seed_s:
    random.seed(int(seed_s))
random.shuffle(items)
for s in items[:n]:
    print(s)
' "$n_node" "${seed:-}")
      fi
    else
      PICKED=("${TARGETS[@]:0:n_node}")
    fi
    TARGETS=("${PICKED[@]}")
  fi
fi

if [[ ${#TARGETS[@]} -eq 0 ]]; then
  if [[ $bind_only -eq 1 ]]; then
    TARGETS=()
  else
    echo "No target containers after picking" >&2
    exit 1
  fi
fi

declare -A ACTIVE_SET=()
for n in "${TARGETS[@]}"; do
  ACTIVE_SET[$n]=1
done
for n in "${ALL_TARGETS[@]}"; do
  if [[ -n ${ACTIVE_SET[$n]+x} ]]; then
    continue
  fi
  INACTIVE_TARGETS+=("$n")
done

if [[ -n "$save_targets" ]]; then
  mkdir -p "$(dirname "$save_targets")" 2>/dev/null || true
  : > "$save_targets"
  printf '%s\n' "${TARGETS[@]}" > "$save_targets"
fi

if [[ "$action" == "install" && -n "$state_file" && $dry_run -eq 0 ]]; then
  mkdir -p "$(dirname "$state_file")" 2>/dev/null || true
  {
    printf 'start_ip=%s\n' "$start_ip"
    printf 'count=%s\n' "$count"
    printf 'nexthop=%s\n' "$nexthop"
    printf 'table=%s\n' "$table"
    printf 'instance=%s\n' "$instance"
  } > "$state_file"
  : > "$state_targets_file"
  printf '%s\n' "${TARGETS[@]}" > "$state_targets_file"
fi

build_sharp_cmd() {
  local a=$1
  local cmd=""
  case "$a" in
    install)
      cmd="sharp install routes ${start_ip} nexthop ${nexthop} ${count}"
      [[ -n "$table" ]] && cmd+=" table ${table}"
      [[ -n "$instance" ]] && cmd+=" instance ${instance}"
      ;;
    remove)
      cmd="sharp remove routes ${start_ip} ${count}"
      [[ -n "$table" ]] && cmd+=" table ${table}"
      [[ -n "$instance" ]] && cmd+=" instance ${instance}"
      ;;
    stop)
      cmd="sharp install stop"
      ;;
    data)
      cmd="sharp data route"
      ;;
  esac
  printf '%s' "$cmd"
}

sharp_cmd_template=""
sharp_cmd_suffix=""
if [[ "$nexthop" == "auto" && "$action" == "install" ]]; then
  sharp_cmd_template="sharp install routes ${start_ip} nexthop "
  sharp_cmd_suffix=""
  [[ -n "$table" ]] && sharp_cmd_suffix+=" table ${table}"
  [[ -n "$instance" ]] && sharp_cmd_suffix+=" instance ${instance}"
  sharp_cmd="${sharp_cmd_template}<auto> ${count}${sharp_cmd_suffix}"
else
  sharp_cmd=$(build_sharp_cmd "$action")
fi

if (( dry_run )); then
  echo "Action: $action"
  echo "vtysh:  $sharp_cmd"
  if (( bind_enabled )); then
    echo "Active CPUs: $active_cpus"
    echo "Inactive CPUs: $inactive_cpus"
  fi
  echo "Targets (${#TARGETS[@]}):"
  for c in "${TARGETS[@]}"; do
    echo "  - $c pid=${PID_MAP[$c]}"
  done
  if [[ ${#INACTIVE_TARGETS[@]} -gt 0 ]]; then
    echo "Inactive Targets (${#INACTIVE_TARGETS[@]}):"
    for c in "${INACTIVE_TARGETS[@]}"; do
      echo "  - $c pid=${PID_MAP[$c]}"
    done
  fi
  exit 0
fi

tmp=$(mktemp -d /tmp/sharpd.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

bind_worker="$tmp/bind_worker.sh"
cat > "$bind_worker" <<'EOF'
#!/bin/sh
set -eu
name=$1
init_pid=$2
cpus=$3
role=$4

if [ -z "$cpus" ]; then
  exit 0
fi

if ! command -v taskset >/dev/null 2>&1; then
  exit 0
fi

cg_rel=$(awk -F: '$1=="0"{print $3; exit}' "/proc/$init_pid/cgroup" 2>/dev/null || true)
if [ -z "$cg_rel" ]; then
  cg_rel=$(awk -F: 'NR==1{print $3; exit}' "/proc/$init_pid/cgroup" 2>/dev/null || true)
fi
if [ -z "$cg_rel" ]; then
  exit 0
fi

if grep -qw cgroup2 /proc/filesystems 2>/dev/null; then
  cg_root=$(awk '$3=="cgroup2" {print $2; exit}' /proc/mounts 2>/dev/null || true)
  [ -n "$cg_root" ] || cg_root=/sys/fs/cgroup
  procs_file="${cg_root%/}${cg_rel}/cgroup.procs"
else
  procs_file=""
fi

if [ -z "$procs_file" ] || [ ! -r "$procs_file" ]; then
  exit 0
fi

fails=0
for p in $(cat "$procs_file" 2>/dev/null | tr '\n' ' '); do
  [ -r "/proc/$p/comm" ] || continue
  comm=$(cat "/proc/$p/comm" 2>/dev/null || true)
  case "$comm" in
    zebra|zebra_dplane|dplane) ;;
    *) continue ;;
  esac

  for t in /proc/"$p"/task/*; do
    tid=${t##*/}
    [ -n "$tid" ] || continue
    if ! taskset -pc "$cpus" "$tid" >/dev/null 2>&1; then
      fails=$((fails + 1))
      if [ "$fails" -le 3 ]; then
        echo "bind_failed name=$name role=$role pid=$p tid=$tid comm=$comm cpus=$cpus" >&2
      fi
    fi
  done
done
EOF
chmod +x "$bind_worker"

if [[ "$action" == "install" && $no_bind -eq 0 && $bind_enabled -eq 1 ]]; then
  echo "binding: active=${#TARGETS[@]} cpus=${active_cpus} inactive=${#INACTIVE_TARGETS[@]} cpus=${inactive_cpus}" >&2
  if [[ ${#TARGETS[@]} -gt 0 ]]; then
    for c in "${TARGETS[@]}"; do
      pid=${PID_MAP[$c]:-}
      [[ -n "$pid" ]] || continue
      echo "$c $pid $active_cpus active"
    done | xargs -r -n4 -P"$jobs" "$bind_worker"
  fi

  if [[ ${#INACTIVE_TARGETS[@]} -gt 0 ]]; then
    for c in "${INACTIVE_TARGETS[@]}"; do
      pid=${PID_MAP[$c]:-}
      [[ -n "$pid" ]] || continue
      echo "$c $pid $inactive_cpus inactive"
    done | xargs -r -n4 -P"$jobs" "$bind_worker"
  fi
  echo "binding: done" >&2
fi

if [[ $bind_only -eq 1 ]]; then
  exit 0
fi

worker="$tmp/worker.sh"
cat > "$worker" <<EOF
#!/bin/sh
set -eu
name=\$1
pid=\$2

if [ "${no_bind}" -eq 0 ] && [ "${bind_enabled}" -eq 1 ]; then
  "${bind_worker}" "\$name" "\$pid" "${active_cpus}" active || true
fi

nh="${nexthop}"
if [ "\$nh" = "auto" ]; then
  nh=\$(${NSENTER[*]} -t "\$pid" -n -- ip -4 route show dev eth0 2>/dev/null \
    | awk '/^default/{for(i=1;i<=NF;i++){if(\$i=="via"){print \$(i+1);exit}}}')
  if [ -z "\$nh" ]; then
    nh=\$(${NSENTER[*]} -t "\$pid" -n -- ip -4 addr show dev eth0 2>/dev/null \
      | awk '/inet /{split(\$2,a,"/"); split(a[1],o,"."); o[4]=1; printf "%s.%s.%s.%s",o[1],o[2],o[3],o[4]; exit}')
  fi
  if [ -z "\$nh" ]; then
    printf "%s,%s,%s,%s,%s\\n" "\$name" "${action}" "${count}" "1" "0" > "${tmp}/r_\${name}.csv"
    printf "auto nexthop detection failed\\n" > "${tmp}/err_\${name}.log"
    exit 0
  fi
  run_cmd="${sharp_cmd_template}\$nh ${count}${sharp_cmd_suffix}"
else
  run_cmd="${sharp_cmd}"
fi

t0=\$(date +%s%N)
out=\$(${NSENTER[*]} -t "\$pid" -m -n -p -- timeout ${timeout_s} vtysh -c "\$run_cmd" 2>&1) || rc=\$?
rc=\${rc:-0}
t1=\$(date +%s%N)
ms=\$(( (t1 - t0) / 1000000 ))

printf "%s,%s,%s,%s,%s\\n" "\$name" "${action}" "${count}" "\$rc" "\$ms" > "${tmp}/r_\${name}.csv"
if [ "\$rc" -ne 0 ]; then
  printf "%s\\n" "\$out" > "${tmp}/err_\${name}.log" || true
fi
EOF
chmod +x "$worker"

echo "name,action,count,rc,cmd_ms"
for c in "${TARGETS[@]}"; do
  echo "$c ${PID_MAP[$c]}"
done | xargs -n2 -P"$jobs" "$worker"

mapfile -t results < <(find "$tmp" -maxdepth 1 -name 'r_*.csv' -type f -print0 2>/dev/null | xargs -0 -r cat | sort)
printf '%s\n' "${results[@]}"

mapfile -t failures < <(find "$tmp" -maxdepth 1 -name 'err_*.log' -type f -printf '%f\n' 2>/dev/null | sed 's/^err_//' | sed 's/\.log$//' | sort)
if [[ ${#failures[@]} -gt 0 ]]; then
  echo "failures: ${#failures[@]}/${#TARGETS[@]}" >&2
  printf '  %s\n' "${failures[@]}" >&2
  for f in "$tmp"/err_*.log; do
    [[ -e "$f" ]] || continue
    echo "----- ${f##*/} -----" >&2
    head -n 50 "$f" >&2 || true
  done
  exit 1
fi
