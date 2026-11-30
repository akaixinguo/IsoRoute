#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  bird_inject_routes.sh install|remove|status [options]

Options:
  --count N             Number of prefixes (default: 10000)
  --start A.B.C.D       Start IPv4 (default: 20.0.0.0)
  --plen P              Prefix length (default: 32)
  --type T              Route type: blackhole|unreachable|prohibit|via (default: blackhole)
  --nexthop E.F.G.H      Nexthop IPv4 (required when --type via)
  --kernel-table ID     Kernel routing table id (default: 254)
  --jobs N              Parallelism (default: 16)
  --sync-start-ms MS    Sync start across containers after MS (default: 0)
  --name-regex REGEX    Container name regex (default: ^birdinj-S1_1$)
  --targets-file PATH   Use exact container names from file (one per line)
  --timeout SEC         Per-container timeout (default: 120)
  --flush-proto         On remove, flush kernel routes with proto 42 in that netns
  --dry-run             Print actions only
EOF
  exit 1
}

[[ $# -ge 1 ]] || usage
action=$1
shift

case "$action" in
  install|remove|status) ;;
  *) usage ;;
esac

count=10000
start_ip="20.0.0.0"
plen=32
route_type="blackhole"
nexthop=""
kernel_table=254
jobs=${JOBS:-16}
name_regex=${NAME_FILTER:-'^birdinj-S1_1$'}
targets_file=""
timeout_s=120
dry_run=0
flush_proto=0
sync_start_ms=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --count) count=$2; shift 2;;
    --start) start_ip=$2; shift 2;;
    --plen) plen=$2; shift 2;;
    --type) route_type=$2; shift 2;;
    --nexthop) nexthop=$2; shift 2;;
    --kernel-table) kernel_table=$2; shift 2;;
    --jobs) jobs=$2; shift 2;;
    --sync-start-ms) sync_start_ms=$2; shift 2;;
    --name-regex) name_regex=$2; shift 2;;
    --targets-file) targets_file=$2; shift 2;;
    --timeout) timeout_s=$2; shift 2;;
    --flush-proto) flush_proto=1; shift;;
    --dry-run) dry_run=1; shift;;
    -h|--help) usage;;
    *) echo "Unknown arg: $1" >&2; usage;;
  esac
done

[[ "$count" =~ ^[0-9]+$ ]] || { echo "--count must be integer" >&2; exit 1; }
[[ "$plen" =~ ^[0-9]+$ ]] || { echo "--plen must be integer" >&2; exit 1; }
(( plen >= 0 && plen <= 32 )) || { echo "--plen must be 0..32" >&2; exit 1; }
[[ "$jobs" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ "$sync_start_ms" =~ ^[0-9]+$ ]] || { echo "--sync-start-ms must be integer" >&2; exit 1; }
[[ "$timeout_s" =~ ^[0-9]+$ ]] || { echo "--timeout must be integer seconds" >&2; exit 1; }
[[ "$kernel_table" =~ ^[0-9]+$ ]] || { echo "--kernel-table must be integer" >&2; exit 1; }
[[ -z "$targets_file" || -f "$targets_file" ]] || { echo "--targets-file not found: $targets_file" >&2; exit 1; }
case "$route_type" in
  blackhole|unreachable|prohibit|via) ;;
  *) echo "--type must be blackhole|unreachable|prohibit|via" >&2; exit 1;;
esac
if [[ "$route_type" == "via" ]]; then
  [[ -n "$nexthop" ]] || { echo "--nexthop required when --type via" >&2; exit 1; }
fi

LK=${LABEL_KEY:-birdinj}
LV=${LABEL_VAL:-enabled}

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

read_target_names() {
  if [[ -n "$targets_file" ]]; then
    awk '
      /^[[:space:]]*#/ { next }
      /^[[:space:]]*$/ { next }
      { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print $0 }
    ' "$targets_file" | sort -u
    return 0
  fi
  get_targets | awk '{print $1}' | awk 'NF' | sort -u
}

declare -A PID_MAP=()
declare -a TARGETS=()

mapfile -t CANDIDATES < <(read_target_names)
[[ ${#CANDIDATES[@]} -gt 0 ]] || { echo "No containers matched name-regex=$name_regex" >&2; exit 1; }

while read -r name pid; do
  [[ -z ${name// } ]] && continue
  PID_MAP[$name]=$pid
  TARGETS+=("$name")
done < <(
  "${D[@]}" inspect --format '{{.Name}} {{.State.Pid}}' "${CANDIDATES[@]}" 2>/dev/null \
    | sed 's|^/||' | awk '$2 > 0 {print $1, $2}'
)

[[ ${#TARGETS[@]} -gt 0 ]] || { echo "No running containers matched name-regex=$name_regex" >&2; exit 1; }

sock="/run/bird_inject.ctl"
pidfile="/run/bird_inject.pid"
sync_deadline_ns=0
if (( sync_start_ms > 0 )); then
  sync_deadline_ns=$(( $(date +%s%N) + sync_start_ms * 1000000 ))
fi

if (( dry_run )); then
  echo "Action: $action"
  echo "Routes:  start=$start_ip/$plen count=$count type=$route_type nexthop=${nexthop:-N/A} kernel_table=$kernel_table"
  echo "Sync:   start_after_ms=$sync_start_ms deadline_ns=$sync_deadline_ns"
  echo "Targets (${#TARGETS[@]}):"
  for c in "${TARGETS[@]}"; do
    echo "  - $c pid=${PID_MAP[$c]}"
  done
  exit 0
fi

tmp=$(mktemp -d /tmp/birdinj.XXXXXX)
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
route_type=$7
nexthop=$8
kernel_table=$9
timeout_s=${10}
sock=${11}
pidfile=${12}
flush_proto=${13}
tmp=${14}
sync_deadline_ns=${15}

cfg="/tmp/bird_inject_${name}.conf"
host_cfg="/proc/${pid}/root${cfg}"

now_ns() {
  date +%s%N
}

wait_deadline() {
  if [ "${sync_deadline_ns}" = "0" ]; then
    return 0
  fi
  i=0
  while [ $i -lt 2000 ]; do
    cur="$(now_ns)"
    if [ "$cur" -ge "$sync_deadline_ns" ]; then
      return 0
    fi
    i=$((i+1))
    sleep 0.01
  done
  return 0
}

ns() {
  __NSENTER__ -t "$pid" -m -n -p -- "$@"
}

gen_cfg() {
  python3 - "$action" "$start_ip" "$plen" "$count" "$route_type" "$nexthop" "$kernel_table" > "$host_cfg" <<'PY'
import ipaddress
import sys

action = sys.argv[1]
start = ipaddress.IPv4Address(sys.argv[2])
plen = int(sys.argv[3])
count = int(sys.argv[4])
route_type = sys.argv[5]
nexthop = sys.argv[6]
kernel_table = int(sys.argv[7])

net0 = ipaddress.IPv4Network(f"{start}/{plen}", strict=False).network_address
step = 1 << (32 - plen) if plen < 32 else 1

print("log stderr all;")
print("router id 1.1.1.1;")
print("protocol device { }")
print("protocol kernel krt_inject {")
print(f"  kernel table {kernel_table};")
print("  ipv4 { import none; export all; };")
print("}")
print("protocol static s_inject {")
print("  ipv4;")
if action == "install":
    for i in range(count):
        addr = ipaddress.IPv4Address(int(net0) + i * step)
        prefix = f"{addr}/{plen}"
        if route_type == "via":
            print(f"  route {prefix} via {nexthop};")
        else:
            print(f"  route {prefix} {route_type};")
print("}")
PY
}

start_or_reload() {
  if ! ns sh -c "test -S '$sock' && test -s '$pidfile' && kill -0 \$(cat '$pidfile') 2>/dev/null" >/dev/null 2>&1; then
    return 2
  fi
  ns timeout "$timeout_s" birdc -s "$sock" configure >/dev/null 2>&1 || return 1
  return 0
}

bird_route_count() {
  out="$(ns timeout "$timeout_s" birdc -s "$sock" "show route count protocol s_inject" 2>/dev/null || true)"
  echo "$out" | awk '
    /[0-9]+/ {
      for (i=1;i<=NF;i++) {
        if ($i ~ /^[0-9]+$/) { print $i; exit }
      }
    }
    END { if (NR==0) print "-1" }
  '
}

kernel_proto_routes() {
  ns ip -o -4 route show table "$kernel_table" 2>/dev/null | awk '
    / proto bird / || / proto 42 / { c++ }
    END { print c+0 }
  '
}

stop_inject() {
  ns sh -c '
    if test -s "'"$pidfile"'"; then
      p="$(cat "'"$pidfile"'" 2>/dev/null || true)"
      if [ -n "$p" ]; then
        kill "$p" 2>/dev/null || true
        i=0
        while [ $i -lt 200 ]; do
          kill -0 "$p" 2>/dev/null || break
          i=$((i+1))
          sleep 0.05
        done
        kill -9 "$p" 2>/dev/null || true
      fi
    fi
    rm -f "'"$pidfile"'" "'"$sock"'" "'"$cfg"'" 2>/dev/null || true
  ' >/dev/null 2>&1 || true

  if [ "$flush_proto" = "1" ]; then
    ns ip -4 route flush table "$kernel_table" proto 42 2>/dev/null || true
  fi
}

rc=0
t0="$(now_ns)"
if [ "$action" = "install" ]; then
  gen_cfg
  wait_deadline
  start_or_reload || rc=$?
elif [ "$action" = "remove" ]; then
  wait_deadline
  gen_cfg
  start_or_reload || rc=$?
  if [ "$flush_proto" = "1" ]; then
    ns ip -4 route flush table "$kernel_table" proto 42 2>/dev/null || true
  fi
elif [ "$action" = "status" ]; then
  wait_deadline
  :
fi
t1="$(now_ns)"
ms=$(( (t1 - t0) / 1000000 ))

brc="-1"
krc="-1"
if [ "$action" != "remove" ] && ns sh -c "test -S '$sock'" >/dev/null 2>&1; then
  brc="$(bird_route_count 2>/dev/null || echo -1)"
fi
if [ "$action" != "remove" ]; then
  krc="$(kernel_proto_routes 2>/dev/null || echo -1)"
fi

printf "%s,%s,%s,%s,%s,%s,%s\n" "$name" "$action" "$count" "$rc" "$ms" "$brc" "$krc" > "${tmp}/r_${name}.csv"
if [ "$rc" -ne 0 ]; then
  printf "rc=%s\n" "$rc" > "${tmp}/err_${name}.log" || true
fi
EOF
sed -i "s|__NSENTER__|${NSENTER[*]}|g" "$worker"
chmod +x "$worker"

echo "name,action,count,rc,cmd_ms,bird_route_count,kernel_proto_routes"
nh_arg="${nexthop:-0.0.0.0}"
for c in "${TARGETS[@]}"; do
  echo "$c ${PID_MAP[$c]} $action $count $start_ip $plen $route_type $nh_arg $kernel_table $timeout_s $sock $pidfile $flush_proto $tmp $sync_deadline_ns"
done | xargs -P"$jobs" -n15 "$worker"

mapfile -t results < <(find "$tmp" -maxdepth 1 -name 'r_*.csv' -type f -print0 2>/dev/null | xargs -0 -r cat | sort)
printf '%s\n' "${results[@]}"

mapfile -t failures < <(find "$tmp" -maxdepth 1 -name 'err_*.log' -type f -printf '%f\n' 2>/dev/null | sed 's/^err_//' | sed 's/\.log$//' | sort)
if [[ ${#failures[@]} -gt 0 ]]; then
  echo "failures: ${#failures[@]}/${#TARGETS[@]}" >&2
  printf '  %s\n' "${failures[@]}" >&2
  exit 1
fi
