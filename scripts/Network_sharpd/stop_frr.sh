#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat >&2 <<'EOF'
Usage:
  stop_frr.sh stop   [options]
  stop_frr.sh start  [options]
  stop_frr.sh status [options]

Options:
  --name-regex REGEX   Container name regex (default: ^S)
  --targets-file PATH  Container names file (one per line)
  --state-file PATH    Save/load stopped container names (default: /tmp/frr_stopped.targets)
  --n-node N           Pick N containers from targets (default: all)
  --pick MODE          first|random (default: first)
  --seed N             Random seed (only with --pick random)
  --jobs N             Parallelism (default: 16)
  --timeout SEC        Per-container timeout (default: 30)
  --only NAME          zebra|frr (default: frr)
  --dry-run            Print actions only
EOF
  exit 1
}

[[ $# -lt 1 ]] && usage
action=$1
shift

name_regex='^S'
targets_file=''
state_file=${STATE_FILE:-/tmp/frr_stopped.targets}
n_node=''
pick_mode='first'
seed=''
jobs=16
timeout_s=30
only='frr'
dry_run=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name-regex) name_regex=$2; shift 2;;
    --targets-file) targets_file=$2; shift 2;;
    --state-file) state_file=$2; shift 2;;
    --n-node) n_node=$2; shift 2;;
    --pick) pick_mode=$2; shift 2;;
    --seed) seed=$2; shift 2;;
    --jobs) jobs=$2; shift 2;;
    --timeout) timeout_s=$2; shift 2;;
    --only) only=$2; shift 2;;
    --dry-run) dry_run=1; shift;;
    -h|--help) usage;;
    *) echo "Unknown arg: $1" >&2; usage;;
  esac
done

case "$action" in
  stop|start|status) ;;
  *) usage ;;
esac
case "$pick_mode" in
  first|random) ;;
  *) echo "--pick must be first|random" >&2; exit 1;;
esac
case "$only" in
  zebra|frr) ;;
  *) echo "--only must be zebra|frr" >&2; exit 1;;
esac
[[ "$jobs" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ "$timeout_s" =~ ^[0-9]+$ ]] || { echo "--timeout must be integer seconds" >&2; exit 1; }
[[ -z "$n_node" ]] || [[ "$n_node" =~ ^[0-9]+$ ]] || { echo "--n-node must be integer" >&2; exit 1; }
[[ -z "$seed" ]] || [[ "$seed" =~ ^[0-9]+$ ]] || { echo "--seed must be integer" >&2; exit 1; }
[[ -z "$seed" || "$pick_mode" == "random" ]] || { echo "--seed requires --pick random" >&2; exit 1; }
[[ -z "$targets_file" || -f "$targets_file" ]] || { echo "--targets-file not found: $targets_file" >&2; exit 1; }
[[ -z "$state_file" || ${state_file:0:1} == "/" ]] || { echo "--state-file must be absolute path" >&2; exit 1; }

get_targets() {
  if [[ -n "$targets_file" ]]; then
    awk '
      /^[[:space:]]*#/ { next }
      /^[[:space:]]*$/ { next }
      { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print $0 }
    ' "$targets_file"
  else
    docker ps --format '{{.Names}}' | grep -E "$name_regex" | sort
  fi
}

pick_targets() {
  local tmp
  tmp=$(mktemp)
  trap 'rm -f "$tmp"' RETURN
  get_targets >"$tmp"
  local total
  total=$(wc -l <"$tmp" | tr -d ' ')
  if [[ "$total" -eq 0 ]]; then
    return 0
  fi

  if [[ -n "$n_node" && "$n_node" -lt "$total" ]]; then
    if [[ "$pick_mode" == "random" ]]; then
      if [[ -n "$seed" ]]; then
        awk -v seed="$seed" 'BEGIN{srand(seed)} { printf("%0.10f\t%s\n", rand(), $0) }' "$tmp" | sort | head -n "$n_node" | cut -f2-
      else
        shuf -n "$n_node" "$tmp"
      fi
    else
      head -n "$n_node" "$tmp"
    fi
  else
    cat "$tmp"
  fi
}

build_cmd() {
  local a=$1
  local cmd=""
  case "$only" in
    zebra)
      case "$a" in
        stop) cmd='sh -lc '"'"'pkill -TERM -x watchfrr 2>/dev/null || true; pkill -TERM -x zebra 2>/dev/null || true; sleep 0.2; pkill -KILL -x zebra 2>/dev/null || true'"'"'' ;;
        start) cmd='sh -lc '"'"'if [ -x /usr/lib/frr/frrinit.sh ]; then /usr/lib/frr/frrinit.sh start zebra >/dev/null 2>&1 || /usr/lib/frr/frrinit.sh start >/dev/null 2>&1; else true; fi'"'"'' ;;
        status) cmd='sh -lc '"'"'pgrep -a -x zebra || true'"'"'' ;;
      esac
      ;;
    frr)
      case "$a" in
        stop) cmd='sh -lc '"'"'if [ -x /usr/lib/frr/frrinit.sh ]; then /usr/lib/frr/frrinit.sh stop >/dev/null 2>&1; else pkill -TERM -x watchfrr 2>/dev/null || true; pkill -TERM -x zebra 2>/dev/null || true; fi'"'"'' ;;
        start) cmd='sh -lc '"'"'if [ -x /usr/lib/frr/frrinit.sh ]; then /usr/lib/frr/frrinit.sh start >/dev/null 2>&1; else true; fi'"'"'' ;;
        status) cmd='sh -lc '"'"'pgrep -a -x watchfrr || true; pgrep -a -x zebra || true'"'"'' ;;
      esac
      ;;
  esac
  printf '%s' "$cmd"
}

run_one() {
  local name=$1
  local start_ns end_ns cmd rc
  start_ns=$(date +%s%N)
  cmd=$(build_cmd "$action")
  if [[ $dry_run -eq 1 ]]; then
    end_ns=$(date +%s%N)
    printf '%s,%s,%s,%s\n' "$name" "$action" 0 $(( (end_ns - start_ns) / 1000000 ))
    return 0
  fi

  if timeout "${timeout_s}s" docker exec "$name" bash -lc "$cmd" >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi
  end_ns=$(date +%s%N)
  printf '%s,%s,%s,%s\n' "$name" "$action" "$rc" $(( (end_ns - start_ns) / 1000000 ))
}

export -f build_cmd run_one
export action only dry_run timeout_s

mapfile -t TARGETS < <(pick_targets)
printf 'name,action,rc,cmd_ms\n'
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  exit 0
fi

results_tmp=$(mktemp)
trap 'rm -f "$results_tmp"' EXIT

printf '%s\n' "${TARGETS[@]}" | xargs -I{} -P "$jobs" bash -lc 'run_one "$@"' _ {} | tee "$results_tmp"

if [[ $dry_run -eq 0 ]]; then
  case "$action" in
    stop)
      mkdir -p "$(dirname "$state_file")" 2>/dev/null || true
      add_tmp=$(mktemp)
      awk -F',' '$2=="stop" && $3=="0" {print $1}' "$results_tmp" | awk 'NF' | sort -u > "$add_tmp"
      cat "$state_file" "$add_tmp" 2>/dev/null | awk 'NF' | sort -u > "${state_file}.new" || true
      mv -f "${state_file}.new" "$state_file" 2>/dev/null || true
      rm -f "$add_tmp" "${state_file}.new" 2>/dev/null || true
      ;;
    start)
      if [[ -f "$state_file" ]]; then
        rm_tmp=$(mktemp)
        awk -F',' '$2=="start" && $3=="0" {print $1}' "$results_tmp" | awk 'NF' | sort -u > "$rm_tmp"
        awk 'FNR==NR {rm[$0]=1; next} !rm[$0] {print}' "$rm_tmp" "$state_file" \
          | awk 'NF' | sort -u > "${state_file}.new" || true
        mv -f "${state_file}.new" "$state_file" 2>/dev/null || true
        rm -f "$rm_tmp" "${state_file}.new" 2>/dev/null || true
      fi
      ;;
  esac
fi
