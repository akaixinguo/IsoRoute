#!/bin/bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-8}
NETNS_JOBS=${NETNS_JOBS:-32}
BIRD_JOBS=${BIRD_JOBS:-32}

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network_bird_inject"
CONFIG_DIR="$NETWORK_DIR/config"

DOCKER_IMAGE=${DOCKER_IMAGE:-"pierky/bird:2.17.1"}
MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"birdinj-mgmt"}
MGMT_BASE=${MGMT_BASE:-"10.252"}
MGMT_MAX_PER_NET=${MGMT_MAX_PER_NET:-900}
LABEL_KEY=${LABEL_KEY:-"birdinj"}
LABEL_VAL=${LABEL_VAL:-"enabled"}
CONTAINER_NAME_PREFIX=${CONTAINER_NAME_PREFIX:-"birdinj-"}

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

MGMT_SLICE_PREFIX=22
mgmt_net_name() { local id=$1; ((id==0)) && echo "$MGMT_NET_PREFIX" || echo "${MGMT_NET_PREFIX}-${id}"; }
mgmt_third_octet() { local id=$1; echo $((id*4)); }
mgmt_subnet() { local id=$1; local third=$(mgmt_third_octet "$id"); echo "${MGMT_BASE}.${third}.0/${MGMT_SLICE_PREFIX}"; }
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
    echo "Need $MGMT_NET_COUNT mgmt networks, but ${MGMT_BASE}.0.0/16 with /${MGMT_SLICE_PREFIX} supports max $max_nets."
    exit 1
  fi
}

gen_node_config_minimal() {
  local PlaneIndex=$1
  local SatIndex=$2
  local node_id
  node_id=$(node_id_for "$PlaneIndex" "$SatIndex")
  local bird_dir="$CONFIG_DIR/$node_id/bird"
  local rid
  rid=$(lo_ip_for "$PlaneIndex" "$SatIndex")
  mkdir -p "$bird_dir"
  cat > "$bird_dir/bird.conf" <<EOF
log stderr all;
router id $rid;
protocol device { }
EOF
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
    ip link set lo up 2>/dev/null || true
    ip route del default 2>/dev/null || true
    ip route add ${gw}/32 dev eth0 2>/dev/null || true
    ip link add dummy0 type dummy 2>/dev/null || true
    ip addr add $dummy_ip/32 dev lo 2>/dev/null || true
    ip link set dummy0 up 2>/dev/null || true
    ip route add default dev dummy0 src $dummy_ip 2>/dev/null || true
  "
}

task_start_bird_inject() {
  local PlaneIndex=$1
  local SatIndex=$2
  local container_name=$3
  local pid=$4

  local rid
  rid=$(lo_ip_for "$PlaneIndex" "$SatIndex")
  local cfg="/tmp/bird_inject_${container_name}.conf"
  local sock="/run/bird_inject.ctl"
  local pidfile="/run/bird_inject.pid"
  local host_cfg="/proc/${pid}/root${cfg}"

  cat > "$host_cfg" <<EOF
log stderr all;
router id $rid;
protocol device { }
protocol kernel krt_inject {
  kernel table 254;
  ipv4 { import none; export all; };
}
protocol static s_inject {
  ipv4;
}
EOF

  nsenter -t "$pid" -m -n -p -- sh -c "
    mkdir -p /run /tmp >/dev/null 2>&1 || true
    command -v bird >/dev/null 2>&1 || exit 1
    command -v birdc >/dev/null 2>&1 || exit 1
    if test -S '$sock' && test -s '$pidfile' && kill -0 \$(cat '$pidfile') 2>/dev/null; then
      exit 0
    fi
    rm -f '$sock' '$pidfile' >/dev/null 2>&1 || true
    bird -c '$cfg' -s '$sock' -P '$pidfile' >/dev/null 2>&1 || exit 1
    i=0
    while [ \$i -lt 200 ]; do
      test -S '$sock' && exit 0
      i=\$((i+1))
      sleep 0.05
    done
    exit 1
  "
}

echo "=== Building ${PlaneNum}x${SatPerPlane} mgmt-only containers (delay=${delay}) ==="
echo "image=$DOCKER_IMAGE"
echo "label=${LABEL_KEY}=${LABEL_VAL}"

echo "--- Phase 0: Preparing per-node config ---"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    gen_node_config_minimal "$PlaneIndex" "$SatIndex"
  done
done

echo "--- Phase 1: Ensuring docker mgmt networks ---"
mgmt_plan_init
for ((id = 0; id < MGMT_NET_COUNT; id++)); do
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

echo "--- Phase 2: Creating containers ---"
sem_init "$DOCKER_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    sem_acquire
    { task_create_node "$PlaneIndex" "$SatIndex"; sem_release; } &
  done
done
wait
sem_close

echo "--- Phase 3: Starting containers ---"
sem_init "$DOCKER_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    sem_acquire
    {
      c="$(container_name_for "$PlaneIndex" "$SatIndex")"
      task_start_node "$c"
      sem_release
    } &
  done
done
wait
sem_close

echo "--- Phase 4: Setting up netns ---"
sem_init "$NETNS_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    sem_acquire
    {
      c="$(container_name_for "$PlaneIndex" "$SatIndex")"
      pid=$(docker inspect -f '{{.State.Pid}}' "$c" 2>/dev/null || echo 0)
      if [[ "$pid" != "0" && -n "${pid// }" ]]; then
        task_setup_netns "$PlaneIndex" "$SatIndex" "$pid"
      fi
      sem_release
    } &
  done
done
wait
sem_close

echo "--- Phase 5: Starting bird (inject instance) ---"
sem_init "$BIRD_JOBS"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    sem_acquire
    {
      c="$(container_name_for "$PlaneIndex" "$SatIndex")"
      pid=$(docker inspect -f '{{.State.Pid}}' "$c" 2>/dev/null || echo 0)
      if [[ "$pid" != "0" && -n "${pid// }" ]]; then
        task_start_bird_inject "$PlaneIndex" "$SatIndex" "$c" "$pid"
      fi
      sem_release
    } &
  done
done
wait
sem_close

echo "############### NET is built (BIRD inject mgmt-only, bird started) #################"
