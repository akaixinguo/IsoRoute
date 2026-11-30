#!/bin/bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-8}
NETNS_JOBS=${NETNS_JOBS:-32}
LINK_JOBS=${LINK_JOBS:-32}
BIRD_JOBS=${BIRD_JOBS:-16}

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network_bird"
CONFIG_DIR="$NETWORK_DIR/config"
OUTPUT_LINKFILE="$CONFIG_DIR/veth_links.txt"
OUTPUT_CONSTELLATION="$CONFIG_DIR/constellation.conf"

DOCKER_IMAGE=${DOCKER_IMAGE:-"pierky/bird:2.17.1"}
MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"bird-mgmt"}
MGMT_BASE=${MGMT_BASE:-"10.254"}
MGMT_MAX_PER_NET=${MGMT_MAX_PER_NET:-900}
LABEL_KEY=${LABEL_KEY:-"bird"}
LABEL_VAL=${LABEL_VAL:-"enabled"}
CONTAINER_NAME_PREFIX=${CONTAINER_NAME_PREFIX:-"bird-"}

if [ "$EUID" -ne 0 ]; then
  echo "Error: Please run as root (sudo)."
  exit 1
fi

if [ "$#" -ne 3 ]; then
  echo "Usage: $0 <PlaneNum> <SatPerPlane> <linkdelay>"
  exit 1
fi

PlaneNum=$1
SatPerPlane=$2
delay=$3

mkdir -p /var/run/netns
mkdir -p "$CONFIG_DIR"

SEM_FD=3
SEM_FIFO=""
sem_init() {
  local n=$1
  SEM_FIFO="$(mktemp -u /tmp/netbuild.XXXXXX.fifo)"
  mkfifo "$SEM_FIFO"
  exec {SEM_FD}<>"$SEM_FIFO"
  rm -f "$SEM_FIFO"
  for ((i=0; i<n; i++)); do
    echo >&$SEM_FD
  done
}
sem_acquire() { read -r -u $SEM_FD; }
sem_release() { echo >&$SEM_FD; }
sem_close() { exec {SEM_FD}>&- || true; }

cleanup() { sem_close; }
trap cleanup EXIT

docker_retry() {
  local t=$1; shift
  local tries=$1; shift
  local i=1
  while true; do
    if timeout "$t" docker "$@"; then
      return 0
    fi
    if (( i >= tries )); then
      echo "docker $* failed after $tries tries"
      return 1
    fi
    sleep 0.2
    ((i++))
  done
}

lo_ip_for() { echo "10.$1.$2.1"; }
node_id_for() { echo "S$1_$2"; }
container_name_for() { echo "${CONTAINER_NAME_PREFIX}S$1_$2"; }
veth_ifname_for_nodes() {
  local n1=$1 n2=$2
  local a=${n1#S}
  local b=${n2#S}
  local ap=${a%%_*} as=${a#*_}
  local bp=${b%%_*} bs=${b#*_}
  printf 'v%02x%02x%02x%02x' "$ap" "$as" "$bp" "$bs"
}

MGMT_SLICE_PREFIX=22
mgmt_net_name() { local id=$1; ((id==0)) && echo "$MGMT_NET_PREFIX" || echo "${MGMT_NET_PREFIX}-${id}"; }
mgmt_third_octet() { local id=$1; echo $((id*4)); }
mgmt_subnet() { local id=$1; local third=$(mgmt_third_octet "$id"); echo "${MGMT_BASE}.${third}.0/22"; }
mgmt_gateway() { local id=$1; local third=$(mgmt_third_octet "$id"); echo "${MGMT_BASE}.${third}.1"; }

mgmt_id_for_node() {
  local plane=$1 sat=$2
  local idx=$(( (plane-1)*SatPerPlane + (sat-1) ))
  echo $(( idx / MGMT_MAX_PER_NET ))
}

mgmt_plan_init() {
  TOTAL_NODES=$((PlaneNum * SatPerPlane))
  MGMT_NET_COUNT=$(( (TOTAL_NODES + MGMT_MAX_PER_NET - 1) / MGMT_MAX_PER_NET ))
  local max_nets=64
  if (( MGMT_NET_COUNT > max_nets )); then
    echo "Need $MGMT_NET_COUNT mgmt networks, but 10.255.0.0/16 with /22 supports max $max_nets."
    exit 1
  fi
}

task_create_node() {
  local PlaneIndex=$1
  local SatIndex=$2
  local node_id
  node_id=$(node_id_for "$PlaneIndex" "$SatIndex")
  local container_name
  container_name=$(container_name_for "$PlaneIndex" "$SatIndex")
  local res_dir="$CONFIG_DIR/result/$container_name"

  mkdir -p "$res_dir"

  if docker container inspect "$container_name" >/dev/null 2>&1; then
    return 0
  fi

  local net_id
  net_id=$(mgmt_id_for_node "$PlaneIndex" "$SatIndex")
  local mgmt_net
  mgmt_net=$(mgmt_net_name "$net_id")

  docker_retry 60 5 create \
    --privileged \
    --name="$container_name" \
    --network "$mgmt_net" \
    --entrypoint /bin/sh \
    --label "$LABEL_KEY=$LABEL_VAL" \
    -v "$CONFIG_DIR/$node_id/bird:/etc/bird" \
    -v "$res_dir:/var/result" \
    "$DOCKER_IMAGE" \
    -c "while :; do sleep 2073600; done" >/dev/null
}

task_start_node() {
  local container_name=$1
  local running
  running=$(docker inspect -f '{{.State.Running}}' "$container_name" 2>/dev/null || echo "false")
  if [[ "$running" == "true" ]]; then
    return 0
  fi
  docker_retry 60 5 start "$container_name" >/dev/null
}

task_setup_netns() {
  local PlaneIndex=$1
  local SatIndex=$2
  local pid=$3

  if [ ! -e "/var/run/netns/$pid" ]; then
    ln -sf "/proc/$pid/ns/net" "/var/run/netns/$pid"
  fi

  local dummy_ip
  dummy_ip=$(lo_ip_for "$PlaneIndex" "$SatIndex")

  local net_id
  net_id=$(mgmt_id_for_node "$PlaneIndex" "$SatIndex")
  local gw
  gw=$(mgmt_gateway "$net_id")

  nsenter -t "$pid" -n sh -c "
    ip route del default 2>/dev/null || true
    ip route add ${gw}/32 dev eth0 2>/dev/null || true
    ip link add dummy0 type dummy 2>/dev/null || true
    ip addr add $dummy_ip/32 dev lo 2>/dev/null || true
    ip link set dummy0 up 2>/dev/null || true
    ip route add default dev dummy0 src $dummy_ip 2>/dev/null || true
  "
}

declare -A PID_MAP
declare -A IP_CACHE
task_build_link() {
  local c1=$1
  local c2=$2
  local lat="${3%ms}"

  local pid1=${PID_MAP[$c1]:-}
  local pid2=${PID_MAP[$c2]:-}
  [[ -z "$pid1" || -z "$pid2" ]] && return 0

  local veth1
  local veth2
  veth1=$(veth_ifname_for_nodes "$c1" "$c2")
  veth2=$(veth_ifname_for_nodes "$c2" "$c1")

  local ip1=${IP_CACHE[$veth1]:-}
  local ip2=${IP_CACHE[$veth2]:-}
  [[ -z "$ip1" || -z "$ip2" ]] && return 0

  if ip link add "$veth1" type veth peer name "$veth2" >/dev/null 2>&1; then
    ip link set "$veth1" netns "$pid1"
    ip link set "$veth2" netns "$pid2"

    nsenter -t "$pid1" -n sh -c "
      ip addr add $ip1 dev $veth1 2>/dev/null || true
      ip link set $veth1 up
      tc qdisc replace dev $veth1 root netem delay ${lat}ms
    " || true

    nsenter -t "$pid2" -n sh -c "
      ip addr add $ip2 dev $veth2 2>/dev/null || true
      ip link set $veth2 up
      tc qdisc replace dev $veth2 root netem delay ${lat}ms
    " || true

    echo "$veth1" >> "$OUTPUT_LINKFILE.tmp"
  fi
}

python3 "$NETWORK_DIR/ipConfigFile_gen.py" "$PlaneNum" "$SatPerPlane"
python3 "$NETWORK_DIR/birdConfigFile_gen.py" "$PlaneNum" "$SatPerPlane"

mgmt_plan_init
for ((id=0; id<MGMT_NET_COUNT; id++)); do
  net="$(mgmt_net_name "$id")"
  subnet="$(mgmt_subnet "$id")"
  gw="$(mgmt_gateway "$id")"

  if docker network inspect "$net" &>/dev/null; then
    cur=$(docker network inspect "$net" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')
    if [[ "$cur" != "$subnet" ]]; then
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

while read -r veth_name ip_addr; do
  [[ -z "${veth_name:-}" ]] && continue
  IP_CACHE["$veth_name"]=$ip_addr
done < <(find "$CONFIG_DIR" -name "veth_ip.conf" -print0 | xargs -0 cat | grep -v "^#" || true)

sem_init "$DOCKER_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    sem_acquire
    { task_create_node "$PlaneIndex" "$SatIndex"; sem_release; } &
  done
done
wait
sem_close

sem_init "$DOCKER_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name=$(container_name_for "$PlaneIndex" "$SatIndex")
    sem_acquire
    { task_start_node "$c_name"; sem_release; } &
  done
done
wait
sem_close

while read -r name pid; do
  clean_name=${name#/}
  node_id=${clean_name#${CONTAINER_NAME_PREFIX}}
  PID_MAP["$node_id"]=$pid
done < <(
  docker ps -q -f "label=$LABEL_KEY=$LABEL_VAL" -f "name=^/${CONTAINER_NAME_PREFIX}S" \
  | xargs -r -n 200 docker inspect --format '{{.Name}} {{.State.Pid}}'
)

sem_init "$NETNS_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    node_id=$(node_id_for "$PlaneIndex" "$SatIndex")
    pid="${PID_MAP[$node_id]:-}"
    [[ -z "$pid" || "$pid" == "0" ]] && continue
    sem_acquire
    { task_setup_netns "$PlaneIndex" "$SatIndex" "$pid"; sem_release; } &
  done
done
wait
sem_close

: > "$OUTPUT_LINKFILE.tmp"
echo "PlaneNum, SatPerPlane, delay" > "$OUTPUT_CONSTELLATION"
echo "$PlaneNum, $SatPerPlane, $delay" >> "$OUTPUT_CONSTELLATION"

sem_init "$LINK_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c1=$(node_id_for "$PlaneIndex" "$SatIndex")
    if [[ $SatIndex -eq 1 && $SatPerPlane -gt 1 ]]; then
      c2=$(node_id_for "$PlaneIndex" "$SatPerPlane")
    else
      c2=$(node_id_for "$PlaneIndex" "$((SatIndex-1))")
    fi
    [[ -z "${PID_MAP[$c1]:-}" || -z "${PID_MAP[$c2]:-}" ]] && continue
    sem_acquire
    { task_build_link "$c1" "$c2" "$delay"; sem_release; } &
  done
done

for SatIndex in $(seq 1 "$SatPerPlane"); do
  for PlaneIndex in $(seq 1 "$PlaneNum"); do
    c1=$(node_id_for "$PlaneIndex" "$SatIndex")
    if [[ $PlaneIndex -eq 1 && $PlaneNum -gt 1 ]]; then
      c2=$(node_id_for "$PlaneNum" "$SatIndex")
    else
      c2=$(node_id_for "$((PlaneIndex-1))" "$SatIndex")
    fi
    [[ -z "${PID_MAP[$c1]:-}" || -z "${PID_MAP[$c2]:-}" ]] && continue
    sem_acquire
    { task_build_link "$c1" "$c2" "$delay"; sem_release; } &
  done
done

wait
sem_close

sort -u "$OUTPUT_LINKFILE.tmp" > "$OUTPUT_LINKFILE"
rm -f "$OUTPUT_LINKFILE.tmp"

BIRD_FAIL_DIR="$(mktemp -d /tmp/bird_fail.XXXXXX)"
trap 'rm -rf "$BIRD_FAIL_DIR" >/dev/null 2>&1 || true' EXIT

start_bird_task() {
  local c_name=$1
  if timeout 60 docker exec "$c_name" sh -c 'bird -c /etc/bird/bird.conf >/dev/null 2>&1 || /usr/sbin/bird -c /etc/bird/bird.conf >/dev/null 2>&1'; then
    return 0
  fi
  sleep 0.2
  if timeout 60 docker exec "$c_name" sh -c 'bird -c /etc/bird/bird.conf >/dev/null 2>&1 || /usr/sbin/bird -c /etc/bird/bird.conf >/dev/null 2>&1'; then
    return 0
  fi
  : > "$BIRD_FAIL_DIR/$c_name"
  return 1
}

sem_init "$BIRD_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name=$(container_name_for "$PlaneIndex" "$SatIndex")
    sem_acquire
    { start_bird_task "$c_name" || true; sem_release; } &
  done
done
wait
sem_close

FAIL_CNT=$(find "$BIRD_FAIL_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
TOTAL=$((PlaneNum * SatPerPlane))
if [[ "$FAIL_CNT" -eq 0 ]]; then
  echo "BIRD: OK ($TOTAL/$TOTAL)."
else
  echo "BIRD: Failed ($FAIL_CNT/$TOTAL)."
  ls -1 "$BIRD_FAIL_DIR" | sort
fi

echo "############### NET is built (BIRD+dummy) #################"
