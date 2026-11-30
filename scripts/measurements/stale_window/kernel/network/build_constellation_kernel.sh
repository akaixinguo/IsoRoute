#!/usr/bin/env bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-8}
NETNS_JOBS=${NETNS_JOBS:-32}
LINK_JOBS=${LINK_JOBS:-32}
FRR_JOBS=${FRR_JOBS:-16}
FRR_START_TIMEOUT_SEC=${FRR_START_TIMEOUT_SEC:-120}
FRR_STATUS_TIMEOUT_SEC=${FRR_STATUS_TIMEOUT_SEC:-30}
FRR_RETRY_ROUNDS=${FRR_RETRY_ROUNDS:-3}
FRR_RETRY_COOLDOWN_SEC=${FRR_RETRY_COOLDOWN_SEC:-3}
FRR_RETRY_JOBS=${FRR_RETRY_JOBS:-4}
FRR_FINAL_RETRY_JOBS=${FRR_FINAL_RETRY_JOBS:-1}
FRR_STATUS_JOBS=${FRR_STATUS_JOBS:-32}
FRR_HEALTH_RETRY_ROUNDS=${FRR_HEALTH_RETRY_ROUNDS:-3}
FRR_HEALTH_SETTLE_SEC=${FRR_HEALTH_SETTLE_SEC:-10}
FRR_INITIAL_HEALTH_SETTLE_SEC=${FRR_INITIAL_HEALTH_SETTLE_SEC:-30}
MGMT_MAX_PER_NET=${MGMT_MAX_PER_NET:-900}
MGMT_SLICE_PREFIX=22
MGMT_NET_START_ID=${MGMT_NET_START_ID:-}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
BASE_CONFIG_DIR="$SCRIPT_DIR/config"

INSTANCE_NAME=${INSTANCE_NAME:-kernel-mesh}
CONTAINER_NAME_PREFIX=${CONTAINER_NAME_PREFIX:-"${INSTANCE_NAME}-"}
MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"frr-mgmt-${INSTANCE_NAME}"}
LABEL_KEY=${LABEL_KEY:-fpm}
LABEL_VAL=${LABEL_VAL:-$INSTANCE_NAME}
CONFIG_DIR=${CONFIG_DIR:-"$BASE_CONFIG_DIR/$INSTANCE_NAME"}
OUTPUT_LINKFILE="$CONFIG_DIR/veth_links.txt"
OUTPUT_CONSTELLATION="$CONFIG_DIR/constellation.conf"
DOCKER_IMAGE=${DOCKER_IMAGE:-quay.io/frrouting/frr:9.1.3}
DOCKER_LOG_DRIVER="${DOCKER_LOG_DRIVER:-none}"
WATCHFRR_DEBUG="${WATCHFRR_DEBUG:-false}"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "please run as root" >&2
  exit 1
fi

if [[ "$#" -ne 3 ]]; then
  echo "Usage: $0 <PlaneNum> <SatPerPlane> <linkdelay>" >&2
  exit 1
fi

PlaneNum=$1
SatPerPlane=$2
delay=$3
TOTAL=$((PlaneNum * SatPerPlane))

mkdir -p /var/run/netns

SEM_FD=3
SEM_FIFO=
FRR_FAIL_DIR=

a_cleanup() {
  exec {SEM_FD}>&- || true
  if [[ -n "${FRR_FAIL_DIR:-}" && -d "$FRR_FAIL_DIR" ]]; then
    rm -rf "$FRR_FAIL_DIR" >/dev/null 2>&1 || true
  fi
}
trap a_cleanup EXIT

sem_init() {
  local count=$1
  SEM_FIFO="$(mktemp -u /tmp/kernel-build.XXXXXX.fifo)"
  mkfifo "$SEM_FIFO"
  exec {SEM_FD}<>"$SEM_FIFO"
  rm -f "$SEM_FIFO"
  for ((i=0; i<count; i++)); do
    printf '\n' >&$SEM_FD
  done
}

sem_acquire() {
  read -r -u "$SEM_FD"
}

sem_release() {
  printf '\n' >&$SEM_FD
}

sem_close() {
  exec {SEM_FD}>&- || true
}

safe_wait_all() {
  local rc=0
  # `wait` may return non-zero if any child exits abnormally. For the FRR
  # startup/health phases we treat that as per-node failure to be collected,
  # not as a reason to abort the whole repair workflow prematurely.
  wait || rc=$?
  return 0
}

docker_retry() {
  local timeout_sec=$1
  shift
  local tries=$1
  shift
  local attempt=1
  while true; do
    if timeout "$timeout_sec" docker "$@"; then
      return 0
    fi
    if (( attempt >= tries )); then
      echo "[ERR] docker $* failed after $tries tries" >&2
      return 1
    fi
    sleep 0.2
    ((attempt++))
  done
}

lo_ip_for() {
  echo "10.$1.$2.1"
}

node_id_for() {
  echo "S$1_$2"
}

container_name_for() {
  echo "${CONTAINER_NAME_PREFIX}$(node_id_for "$1" "$2")"
}

mgmt_net_name() {
  local id=$1
  if (( id == 0 )); then
    echo "$MGMT_NET_PREFIX"
  else
    echo "${MGMT_NET_PREFIX}-${id}"
  fi
}

mgmt_global_id() {
  local id=$1
  echo $((MGMT_NET_START_ID + id))
}

mgmt_third_octet() {
  local id=$1
  echo $((id * 4))
}

mgmt_subnet() {
  local id=$1
  local third
  third=$(mgmt_third_octet "$(mgmt_global_id "$id")")
  echo "10.255.${third}.0/22"
}

mgmt_gateway() {
  local id=$1
  local third
  third=$(mgmt_third_octet "$(mgmt_global_id "$id")")
  echo "10.255.${third}.1"
}

mgmt_id_for_node() {
  local plane=$1
  local sat=$2
  local idx=$(((plane - 1) * SatPerPlane + (sat - 1)))
  echo $((idx / MGMT_MAX_PER_NET))
}

mgmt_plan_init() {
  MGMT_NET_COUNT=$(((TOTAL + MGMT_MAX_PER_NET - 1) / MGMT_MAX_PER_NET))
  local max_nets=64
  if (( MGMT_NET_COUNT > max_nets )); then
    echo "[ERR] need $MGMT_NET_COUNT mgmt networks, but /16 with /22 supports max $max_nets" >&2
    exit 1
  fi
  echo "[INFO] Mgmt split: total=$TOTAL per_net=$MGMT_MAX_PER_NET nets=$MGMT_NET_COUNT"
}

mgmt_collect_used_ids() {
  docker network ls --format '{{.Name}}' | while read -r net; do
    [[ -z "$net" ]] && continue
    local subnet
    subnet=$(docker network inspect "$net" -f '{{if .IPAM.Config}}{{(index .IPAM.Config 0).Subnet}}{{end}}' 2>/dev/null || true)
    if [[ "$subnet" =~ ^10\.255\.([0-9]+)\.0/22$ ]]; then
      local third=${BASH_REMATCH[1]}
      if (( third % 4 == 0 )); then
        echo $((third / 4))
      fi
    fi
  done | sort -n | uniq
}

mgmt_select_start_id() {
  local max_nets=64
  if [[ -n "$MGMT_NET_START_ID" ]]; then
    if ! [[ "$MGMT_NET_START_ID" =~ ^[0-9]+$ ]]; then
      echo "[ERR] MGMT_NET_START_ID must be an integer, got '$MGMT_NET_START_ID'" >&2
      exit 1
    fi
    if (( MGMT_NET_START_ID + MGMT_NET_COUNT > max_nets )); then
      echo "[ERR] MGMT_NET_START_ID=$MGMT_NET_START_ID leaves insufficient /22 slots for $MGMT_NET_COUNT networks" >&2
      exit 1
    fi
    return
  fi

  mapfile -t used_ids < <(mgmt_collect_used_ids)
  local start
  for ((start=1; start + MGMT_NET_COUNT <= max_nets; start++)); do
    local free=1
    local offset
    for ((offset=0; offset<MGMT_NET_COUNT; offset++)); do
      local candidate=$((start + offset))
      local used
      for used in "${used_ids[@]:-}"; do
        if [[ "$used" == "$candidate" ]]; then
          free=0
          break
        fi
      done
      if (( free == 0 )); then
        break
      fi
    done
    if (( free == 1 )); then
      MGMT_NET_START_ID=$start
      return
    fi
  done

  echo "[ERR] could not find $MGMT_NET_COUNT contiguous free /22 mgmt network slots under 10.255.0.0/16" >&2
  exit 1
}

task_create_node() {
  local plane=$1
  local sat=$2
  local node_id
  node_id=$(node_id_for "$plane" "$sat")
  local container_name
  container_name=$(container_name_for "$plane" "$sat")
  local result_dir="$CONFIG_DIR/result/$container_name"
  local net_id
  net_id=$(mgmt_id_for_node "$plane" "$sat")
  local mgmt_net
  mgmt_net=$(mgmt_net_name "$net_id")

  mkdir -p "$result_dir"

  if docker container inspect "$container_name" >/dev/null 2>&1; then
    return 0
  fi

  docker_retry 60 5 create \
    --log-driver="$DOCKER_LOG_DRIVER" \
    --privileged \
    --name="$container_name" \
    --network "$mgmt_net" \
    --entrypoint /bin/sh \
    -e watchfrr_debug="$WATCHFRR_DEBUG" \
    --label "$LABEL_KEY=$LABEL_VAL" \
    -v "$CONFIG_DIR/$node_id/frr:/etc/frr" \
    -v "$result_dir:/var/result" \
    "$DOCKER_IMAGE" \
    -c 'while :; do sleep 2073600; done' >/dev/null
}

task_start_node() {
  local container_name=$1
  local running
  running=$(docker inspect -f '{{.State.Running}}' "$container_name" 2>/dev/null || echo false)
  if [[ "$running" == "true" ]]; then
    return 0
  fi
  docker_retry 60 5 start "$container_name" >/dev/null
}

task_setup_netns() {
  local plane=$1
  local sat=$2
  local pid=$3
  local dummy_ip
  dummy_ip=$(lo_ip_for "$plane" "$sat")
  local net_id
  net_id=$(mgmt_id_for_node "$plane" "$sat")
  local gw
  gw=$(mgmt_gateway "$net_id")

  if [[ ! -e "/var/run/netns/$pid" ]]; then
    ln -sf "/proc/$pid/ns/net" "/var/run/netns/$pid"
  fi

  nsenter -t "$pid" -n sh -c "
    ip route del default 2>/dev/null || true
    ip route add ${gw}/32 dev eth0 2>/dev/null || true
    ip addr add $dummy_ip/32 dev lo 2>/dev/null || true
    ip link del dummy0 2>/dev/null || true
  "
}

declare -A PID_MAP
declare -A IP_CACHE

task_build_link() {
  local c1=$1
  local c2=$2
  local latency_ms=${3%ms}

  [[ -z "$latency_ms" ]] && { echo "[ERR] missing latency for $c1 <-> $c2" >&2; return 1; }

  local pid1=${PID_MAP[$c1]:-}
  local pid2=${PID_MAP[$c2]:-}
  [[ -z "$pid1" || -z "$pid2" ]] && return 0

  local veth1="v${c1}_${c2}"
  local veth2="v${c2}_${c1}"
  local ip1=${IP_CACHE[$veth1]:-}
  local ip2=${IP_CACHE[$veth2]:-}
  [[ -z "$ip1" || -z "$ip2" ]] && return 0

  if ip link add "$veth1" type veth peer name "$veth2" >/dev/null 2>&1; then
    ip link set "$veth1" netns "$pid1"
    ip link set "$veth2" netns "$pid2"

    nsenter -t "$pid1" -n sh -c "
      ip addr add $ip1 dev $veth1 2>/dev/null || true
      ip link set $veth1 up
      tc qdisc replace dev $veth1 root netem delay ${latency_ms}ms
    " || true

    nsenter -t "$pid2" -n sh -c "
      ip addr add $ip2 dev $veth2 2>/dev/null || true
      ip link set $veth2 up
      tc qdisc replace dev $veth2 root netem delay ${latency_ms}ms
    " || true

    echo "$veth1" >> "$OUTPUT_LINKFILE.tmp"
  fi
}

start_frr_task() {
  local container_name=$1
  timeout "$FRR_START_TIMEOUT_SEC" docker exec "$container_name" /usr/lib/frr/frrinit.sh start >/dev/null 2>&1
}

check_frr_healthy() {
  local container_name=$1
  local status
  if ! status=$(timeout "$FRR_STATUS_TIMEOUT_SEC" docker exec "$container_name" /usr/lib/frr/frrinit.sh status 2>&1); then
    return 1
  fi

  local svc
  for svc in watchfrr zebra mgmtd ospfd staticd; do
    grep -q "Status of $svc: running" <<<"$status" || return 1
  done
  return 0
}

collect_round_failures() {
  mapfile -t ROUND_FAILS < <(find "$FRR_FAIL_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort)
}

print_name_list() {
  local name
  for name in "$@"; do
    echo "$name"
  done
}

run_frr_start_round() {
  local round_label=$1
  local jobs=$2
  shift 2
  local nodes=("$@")

  ROUND_FAILS=()
  rm -f "$FRR_FAIL_DIR"/* >/dev/null 2>&1 || true
  if (( ${#nodes[@]} == 0 )); then
    return 0
  fi

  echo "  > FRR start round ${round_label}: nodes=${#nodes[@]} parallel=${jobs}"
  sem_init "$jobs"
  local container_name
  for container_name in "${nodes[@]}"; do
    sem_acquire
    {
      if ! start_frr_task "$container_name"; then
        : > "$FRR_FAIL_DIR/$container_name"
      fi
      sem_release
    } &
  done
  safe_wait_all
  sem_close
  collect_round_failures

  if (( ${#ROUND_FAILS[@]} == 0 )); then
    echo "  > FRR start round ${round_label}: all succeeded"
  else
    echo "  > FRR start round ${round_label}: failed=${#ROUND_FAILS[@]}"
    print_name_list "${ROUND_FAILS[@]}"
  fi
}

run_frr_health_check() {
  local round_label=$1
  local jobs=$2
  shift 2
  local nodes=("$@")

  ROUND_UNHEALTHY=()
  rm -f "$FRR_FAIL_DIR"/* >/dev/null 2>&1 || true
  if (( ${#nodes[@]} == 0 )); then
    return 0
  fi

  echo "  > FRR health check ${round_label}: nodes=${#nodes[@]} parallel=${jobs}"
  sem_init "$jobs"
  local container_name
  for container_name in "${nodes[@]}"; do
    sem_acquire
    {
      if ! check_frr_healthy "$container_name"; then
        : > "$FRR_FAIL_DIR/$container_name"
      fi
      sem_release
    } &
  done
  safe_wait_all
  sem_close
  mapfile -t ROUND_UNHEALTHY < <(find "$FRR_FAIL_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort)

  if (( ${#ROUND_UNHEALTHY[@]} == 0 )); then
    echo "  > FRR health check ${round_label}: all healthy"
  else
    echo "  > FRR health check ${round_label}: unhealthy=${#ROUND_UNHEALTHY[@]}"
    print_name_list "${ROUND_UNHEALTHY[@]}"
  fi
}

echo "=== Building kernel mesh ${PlaneNum} x ${SatPerPlane} ==="
echo "--- Phase 0: Preparation ---"
mkdir -p "$CONFIG_DIR"
python3 "$SCRIPT_DIR/ipConfigFile_gen.py" "$PlaneNum" "$SatPerPlane" "$CONFIG_DIR"
python3 "$SCRIPT_DIR/frrConfigFile_gen.py" "$PlaneNum" "$SatPerPlane" "$CONFIG_DIR"

mgmt_plan_init
mgmt_select_start_id
echo "[INFO] Mgmt start slot: ${MGMT_NET_START_ID}"

for ((id=0; id<MGMT_NET_COUNT; id++)); do
  net=$(mgmt_net_name "$id")
  subnet=$(mgmt_subnet "$id")
  gw=$(mgmt_gateway "$id")

  if docker network inspect "$net" >/dev/null 2>&1; then
    current=$(docker network inspect "$net" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')
    if [[ "$current" != "$subnet" ]]; then
      echo "  [WARN] recreating mgmt net $net ($current -> $subnet)"
      docker network rm "$net" >/dev/null 2>&1 || true
      docker network create --driver bridge --internal \
        --opt com.docker.network.bridge.enable_ip_masquerade=false \
        --subnet "$subnet" --gateway "$gw" "$net" >/dev/null
    fi
  else
    docker network create --driver bridge --internal \
      --opt com.docker.network.bridge.enable_ip_masquerade=false \
      --subnet "$subnet" --gateway "$gw" "$net" >/dev/null
  fi
done

echo "  - caching IP configurations"
while read -r veth_name ip_addr; do
  [[ -z "${veth_name:-}" ]] && continue
  IP_CACHE["$veth_name"]=$ip_addr
done < <(find "$CONFIG_DIR" -name 'veth_ip.conf' -print0 | xargs -0 cat | grep -v '^#' || true)

echo "--- Phase 1A: Creating Containers (parallel=$DOCKER_JOBS) ---"
start_t=$(date +%s)
sem_init "$DOCKER_JOBS"
for plane in $(seq 1 "$PlaneNum"); do
  for sat in $(seq 1 "$SatPerPlane"); do
    sem_acquire
    {
      task_create_node "$plane" "$sat"
      sem_release
    } &
  done
done
wait
sem_close
echo "  > Containers created in $(($(date +%s) - start_t))s"

echo "--- Phase 1B: Starting Containers (parallel=$DOCKER_JOBS) ---"
start_t=$(date +%s)
sem_init "$DOCKER_JOBS"
for plane in $(seq 1 "$PlaneNum"); do
  for sat in $(seq 1 "$SatPerPlane"); do
    c_name=$(container_name_for "$plane" "$sat")
    sem_acquire
    {
      task_start_node "$c_name"
      sem_release
    } &
  done
done
wait
sem_close
echo "  > Containers started in $(($(date +%s) - start_t))s"

echo "--- Phase 1.5: Mapping PIDs ---"
while read -r name pid; do
  clean_name=${name#/}
  node_id=${clean_name#${CONTAINER_NAME_PREFIX}}
  PID_MAP["$node_id"]=$pid
done < <(
  docker ps -q -f "label=$LABEL_KEY=$LABEL_VAL" -f "name=^/${CONTAINER_NAME_PREFIX}S" \
  | xargs -r -n 200 docker inspect --format '{{.Name}} {{.State.Pid}}'
)

echo "  > Mapped ${#PID_MAP[@]} PIDs"

echo "--- Phase 1C: Configuring Netns (parallel=$NETNS_JOBS) ---"
start_t=$(date +%s)
sem_init "$NETNS_JOBS"
for plane in $(seq 1 "$PlaneNum"); do
  for sat in $(seq 1 "$SatPerPlane"); do
    node_id=$(node_id_for "$plane" "$sat")
    pid=${PID_MAP[$node_id]:-}
    [[ -z "$pid" || "$pid" == 0 ]] && continue
    sem_acquire
    {
      task_setup_netns "$plane" "$sat" "$pid"
      sem_release
    } &
  done
done
wait
sem_close
echo "  > Netns configured in $(($(date +%s) - start_t))s"

echo "--- Phase 2: Building Links (parallel=$LINK_JOBS) ---"
start_t=$(date +%s)
: > "$OUTPUT_LINKFILE.tmp"
echo 'PlaneNum, SatPerPlane, delay' > "$OUTPUT_CONSTELLATION"
echo "$PlaneNum, $SatPerPlane, $delay" >> "$OUTPUT_CONSTELLATION"
sem_init "$LINK_JOBS"

for plane in $(seq 1 "$PlaneNum"); do
  for sat in $(seq 1 "$SatPerPlane"); do
    c1=$(node_id_for "$plane" "$sat")
    if [[ $sat -eq 1 && $SatPerPlane -gt 1 ]]; then
      c2=$(node_id_for "$plane" "$SatPerPlane")
    else
      c2=$(node_id_for "$plane" "$((sat - 1))")
    fi
    [[ -z "${PID_MAP[$c1]:-}" || -z "${PID_MAP[$c2]:-}" ]] && continue
    sem_acquire
    {
      task_build_link "$c1" "$c2" "$delay"
      sem_release
    } &
  done
done

for sat in $(seq 1 "$SatPerPlane"); do
  for plane in $(seq 1 "$PlaneNum"); do
    c1=$(node_id_for "$plane" "$sat")
    if [[ $plane -eq 1 && $PlaneNum -gt 1 ]]; then
      c2=$(node_id_for "$PlaneNum" "$sat")
    else
      c2=$(node_id_for "$((plane - 1))" "$sat")
    fi
    [[ -z "${PID_MAP[$c1]:-}" || -z "${PID_MAP[$c2]:-}" ]] && continue
    sem_acquire
    {
      task_build_link "$c1" "$c2" "$delay"
      sem_release
    } &
  done
done

wait
sem_close
sort -u "$OUTPUT_LINKFILE.tmp" > "$OUTPUT_LINKFILE"
rm -f "$OUTPUT_LINKFILE.tmp"
echo "  > Links built in $(($(date +%s) - start_t))s"

echo "--- Phase 3: Starting FRR (parallel=$FRR_JOBS) ---"
start_t=$(date +%s)
FRR_FAIL_DIR=$(mktemp -d /tmp/kernel-frr-fail.XXXXXX)
declare -a ROUND_FAILS=()
declare -a ROUND_UNHEALTHY=()
declare -a ALL_CONTAINERS=()

a_for_each_container() {
  local plane
  local sat
  for plane in $(seq 1 "$PlaneNum"); do
    for sat in $(seq 1 "$SatPerPlane"); do
      ALL_CONTAINERS+=("$(container_name_for "$plane" "$sat")")
    done
  done
}

a_for_each_container
run_frr_start_round 1 "$FRR_JOBS" "${ALL_CONTAINERS[@]}"

declare -a PENDING_FAILS=("${ROUND_FAILS[@]}")
if (( ${#PENDING_FAILS[@]} > 0 )); then
  local_round=2
  while (( local_round <= FRR_RETRY_ROUNDS && ${#PENDING_FAILS[@]} > 0 )); do
    sleep "$FRR_RETRY_COOLDOWN_SEC"
    retry_jobs="$FRR_RETRY_JOBS"
    if (( local_round == FRR_RETRY_ROUNDS )); then
      retry_jobs="$FRR_FINAL_RETRY_JOBS"
    fi
    run_frr_start_round "$local_round" "$retry_jobs" "${PENDING_FAILS[@]}"
    PENDING_FAILS=("${ROUND_FAILS[@]}")
    ((local_round++))
  done
fi

if (( FRR_INITIAL_HEALTH_SETTLE_SEC > 0 )); then
  echo "  > FRR post-start settle: ${FRR_INITIAL_HEALTH_SETTLE_SEC}s before initial health check"
  sleep "$FRR_INITIAL_HEALTH_SETTLE_SEC"
fi

run_frr_health_check all "$FRR_STATUS_JOBS" "${ALL_CONTAINERS[@]}"
declare -a FINAL_UNHEALTHY=("${ROUND_UNHEALTHY[@]}")
if (( ${#FINAL_UNHEALTHY[@]} > 0 )); then
  health_round=1
  while (( health_round <= FRR_HEALTH_RETRY_ROUNDS && ${#FINAL_UNHEALTHY[@]} > 0 )); do
    echo "  > FRR health gate retry ${health_round}/${FRR_HEALTH_RETRY_ROUNDS}: nodes=${#FINAL_UNHEALTHY[@]} parallel=$FRR_FINAL_RETRY_JOBS settle=${FRR_HEALTH_SETTLE_SEC}s"
    sleep "$FRR_HEALTH_SETTLE_SEC"
    run_frr_start_round "health-retry-${health_round}" "$FRR_FINAL_RETRY_JOBS" "${FINAL_UNHEALTHY[@]}"
    sleep "$FRR_HEALTH_SETTLE_SEC"
    run_frr_health_check "post-health-retry-${health_round}" "$FRR_FINAL_RETRY_JOBS" "${FINAL_UNHEALTHY[@]}"
    FINAL_UNHEALTHY=("${ROUND_UNHEALTHY[@]}")
    ((health_round++))
  done
fi

fail_count=${#FINAL_UNHEALTHY[@]}
cost=$(($(date +%s) - start_t))
if (( fail_count == 0 )); then
  echo "FRR: OK ($TOTAL/$TOTAL) in ${cost}s"
else
  echo "FRR: Failed ($fail_count/$TOTAL) in ${cost}s"
  echo 'Failed list:'
  print_name_list "${FINAL_UNHEALTHY[@]}"
  exit 1
fi

echo '############### NET is built (kernel FRR only) #################'
