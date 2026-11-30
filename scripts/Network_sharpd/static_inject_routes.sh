#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  static_inject_routes.sh install|remove [options]

Options:
  --count N           Number of prefixes (default: 10000)
  --start A.B.C.D     Start IPv4 (default: 20.0.0.0)
  --plen P            Prefix length (default: 32)
  --dev DEV           Static route nexthop dev (default: Null0)
  --jobs N            Parallelism (default: 16)
  --name-regex REGEX  Container name regex (default: ^S1_1$)
  --timeout SEC       Per-container vtysh timeout (default: 300)
  --dry-run           Print actions only
EOF
  exit 1
}

[[ $# -lt 1 ]] && usage
action=$1
shift

count=10000
start_ip="20.0.0.0"
plen=32
route_dev="Null0"
jobs=${JOBS:-16}
name_regex=${NAME_FILTER:-'^S1_1$'}
timeout_s=300
dry_run=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --count) count=$2; shift 2;;
    --start) start_ip=$2; shift 2;;
    --plen) plen=$2; shift 2;;
    --dev) route_dev=$2; shift 2;;
    --jobs) jobs=$2; shift 2;;
    --name-regex) name_regex=$2; shift 2;;
    --timeout) timeout_s=$2; shift 2;;
    --dry-run) dry_run=1; shift;;
    -h|--help) usage;;
    *) echo "Unknown arg: $1" >&2; usage;;
  esac
done

case "$action" in
  install|remove) ;;
  *) usage ;;
esac

[[ "$count" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ "$plen" =~ ^[0-9]+$ ]] || { echo "--plen must be integer" >&2; exit 1; }
(( plen >= 0 && plen <= 32 )) || { echo "--plen must be 0..32" >&2; exit 1; }
[[ "$jobs" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ "$timeout_s" =~ ^[0-9]+$ ]] || { echo "--timeout must be integer seconds" >&2; exit 1; }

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
declare -a TARGETS=()

while read -r name pid; do
  [[ -z $name ]] && continue
  PID_MAP[$name]=$pid
  TARGETS+=("$name")
done < <(get_targets)

[[ ${#TARGETS[@]} -eq 0 ]] && { echo "No containers matched name-regex=$name_regex"; exit 1; }

if (( dry_run )); then
  echo "Action: $action"
  echo "Routes:  start=$start_ip/$plen count=$count dev=$route_dev"
  echo "Targets (${#TARGETS[@]}):"
  for c in "${TARGETS[@]}"; do
    echo "  - $c pid=${PID_MAP[$c]}"
  done
  exit 0
fi

tmp=$(mktemp -d /tmp/staticd.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

worker="$tmp/worker.sh"
cat > "$worker" <<'EOF'
#!/bin/sh
set -eu
name=$1
pid=$2
action=$3
count=$4
start_ip=$5
plen=$6
route_dev=$7
timeout_s=$8
tmp=$9
shift 9

host_cfg="/proc/${pid}/root/tmp/static_${name}_$$.conf"
cfg="/tmp/static_${name}_$$.conf"

python3 - "$action" "$start_ip" "$plen" "$count" "$route_dev" > "$host_cfg" <<'PY'
import ipaddress
import sys

action = sys.argv[1]
start = ipaddress.IPv4Address(sys.argv[2])
plen = int(sys.argv[3])
count = int(sys.argv[4])
route_dev = sys.argv[5]

step = 1 << (32 - plen) if plen < 32 else 1
net0 = ipaddress.IPv4Network(f"{start}/{plen}", strict=False).network_address

for i in range(count):
    addr = ipaddress.IPv4Address(int(net0) + i * step)
    prefix = f"{addr}/{plen}"
    if action == "install":
        print(f"ip route {prefix} {route_dev}")
    else:
        print(f"no ip route {prefix} {route_dev}")
PY

t0=$(date +%s%N)
out=$(__NSENTER__ -t "$pid" -m -n -p -- timeout "$timeout_s" vtysh -f "$cfg" 2>&1) || rc=$?
rc=${rc:-0}
t1=$(date +%s%N)
ms=$(( (t1 - t0) / 1000000 ))

rm -f "$host_cfg" >/dev/null 2>&1 || true

printf "%s,%s,%s,%s,%s\\n" "$name" "$action" "$count" "$rc" "$ms" > "${tmp}/r_${name}.csv"
if [ "$rc" -ne 0 ]; then
  printf "%s\\n" "$out" > "${tmp}/err_${name}.log" || true
fi
EOF
sed -i "s|__NSENTER__|${NSENTER[*]}|g" "$worker"
chmod +x "$worker"

echo "name,action,count,rc,cmd_ms"
for c in "${TARGETS[@]}"; do
  echo "$c ${PID_MAP[$c]} $action $count $start_ip $plen $route_dev $timeout_s $tmp"
done | xargs -n9 -P"$jobs" "$worker"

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
