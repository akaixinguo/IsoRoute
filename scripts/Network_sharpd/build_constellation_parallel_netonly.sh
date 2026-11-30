#!/bin/bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-8}
NETNS_JOBS=${NETNS_JOBS:-32}
FRR_JOBS=${FRR_JOBS:-16}

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network_sharpd"
CONFIG_DIR="$NETWORK_DIR/config"
OUTPUT_LINKFILE="$CONFIG_DIR/veth_links.txt"
OUTPUT_CONSTELLATION="$CONFIG_DIR/constellation.conf"

# DOCKER_IMAGE=${DOCKER_IMAGE:-"frr-ospf-nflood-nage-nkrnl:sharpd"}
DOCKER_IMAGE=${DOCKER_IMAGE:-"frr-ospf-nflood-nage:sharpd"}
# DOCKER_IMAGE=${DOCKER_IMAGE:-"frr-no-netlink-listen:sharpd"}
# DOCKER_IMAGE=${DOCKER_IMAGE:-"frr-no-netlink-listen:sharpd_v2"}
# DOCKER_IMAGE="quay.io/frrouting/frr:10.2.5"
SHARPD_ENABLE=${SHARPD_ENABLE:-auto} # auto|yes|no
FPM_LABEL_KEY="fpm"
FPM_LABEL_VALUE="enabled"
DOCKER_LOG_DRIVER="${DOCKER_LOG_DRIVER:-none}"
WATCHFRR_DEBUG="${WATCHFRR_DEBUG:-false}"

if [ "$EUID" -ne 0 ]; then
  echo "❌ Error: Please run as root (sudo)."
  exit 1
fi

if [ "$#" -ne 3 ]; then
  echo "Usage: $0 <PlaneNum> <SatPerPlane> <linkdelay>"
  exit 1
fi

PlaneNum=$1
SatPerPlane=$2
delay=$3

has_sharpd=0
if [[ "$SHARPD_ENABLE" == "yes" ]]; then
  has_sharpd=1
elif [[ "$SHARPD_ENABLE" == "no" ]]; then
  has_sharpd=0
else
  if docker run --rm --entrypoint /bin/sh "$DOCKER_IMAGE" -ec 'test -x /usr/lib/frr/sharpd || test -x /usr/sbin/sharpd' >/dev/null 2>&1; then
    has_sharpd=1
  else
    has_sharpd=0
  fi
fi

if (( has_sharpd )); then
  echo "=== Building $PlaneNum x $SatPerPlane constellation (mgmt-only, no inter-container veth, sharpd enabled) ==="
else
  echo "=== Building $PlaneNum x $SatPerPlane constellation (mgmt-only, no inter-container veth, sharpd missing -> fallback to staticd) ==="
fi

mkdir -p /var/run/netns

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

cleanup() {
  sem_close
}
trap cleanup EXIT

docker_retry() {
  local t=$1
  shift
  local tries=$1
  shift
  local i=1
  while true; do
    if timeout "$t" docker "$@"; then
      return 0
    fi
    if ((i >= tries)); then
      echo "  [ERR] docker $* failed after $tries tries"
      return 1
    fi
    sleep 0.2
    ((i++))
  done
}

lo_ip_for() { echo "10.$1.$2.1"; }

gen_node_config_minimal() {
  local PlaneIndex=$1
  local SatIndex=$2
  local container_name="S${PlaneIndex}_${SatIndex}"
  local node_dir="$CONFIG_DIR/$container_name/frr"
  local frr_conf
  local lo_ip
  lo_ip=$(lo_ip_for "$PlaneIndex" "$SatIndex")
  mkdir -p "$node_dir"
  cp -f "$NETWORK_DIR/example_file/daemons.example" "$node_dir/daemons"
  cp -f "$NETWORK_DIR/example_file/vtysh.conf.example" "$node_dir/vtysh.conf"
  frr_conf="$node_dir/frr.conf"
  cp -f "$NETWORK_DIR/example_file/frr.conf.example" "$frr_conf"
  # Keep sharpd tests on the same zebra dplane queue limit as the paper configs.
  if ! grep -Fqx "zebra dplane limit 10000" "$frr_conf"; then
    sed -i '5i zebra dplane limit 10000' "$frr_conf" 2>/dev/null || true
  fi
  sed -i -E "s/^ip router-id .*/ip router-id ${lo_ip}/" "$frr_conf" 2>/dev/null || true
  sed -i -E "s/^(\\s*)ip address .*/\\1ip address ${lo_ip}\\/32/" "$frr_conf" 2>/dev/null || true
}

task_create_node() {
  local PlaneIndex=$1
  local SatIndex=$2
  local container_name="S${PlaneIndex}_${SatIndex}"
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
    --log-driver="$DOCKER_LOG_DRIVER" \
    --privileged \
    --name="$container_name" \
    --network "$mgmt_net" \
    --entrypoint /bin/sh \
    -e watchfrr_debug="$WATCHFRR_DEBUG" \
    --label "$FPM_LABEL_KEY=$FPM_LABEL_VALUE" \
    -v "$CONFIG_DIR/$container_name/frr:/etc/frr" \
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
  local container_name=$1
  local pid=$2

  if [ ! -e "/var/run/netns/$pid" ]; then
    ln -sf "/proc/$pid/ns/net" "/var/run/netns/$pid"
  fi

  local tmp=${container_name#S}
  local PlaneIndex=${tmp%%_*}
  local SatIndex=${tmp##*_}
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
    " >/dev/null 2>&1 || true
}

declare -A PID_MAP

MGMT_NET_PREFIX="frr-mgmt"
MGMT_SLICE_PREFIX=22
MGMT_MAX_PER_NET=${MGMT_MAX_PER_NET:-900}

mgmt_net_name() { local id=$1; ((id == 0)) && echo "$MGMT_NET_PREFIX" || echo "${MGMT_NET_PREFIX}-${id}"; }
mgmt_third_octet() { local id=$1; echo $((id * 4)); }
mgmt_subnet() { local id=$1; local third=$(mgmt_third_octet "$id"); echo "10.255.${third}.0/22"; }
mgmt_gateway() { local id=$1; local third=$(mgmt_third_octet "$id"); echo "10.255.${third}.1"; }

mgmt_id_for_node() {
  local plane=$1 sat=$2
  local idx=$(((plane - 1) * SatPerPlane + (sat - 1)))
  echo $((idx / MGMT_MAX_PER_NET))
}

mgmt_plan_init() {
  TOTAL_NODES=$((PlaneNum * SatPerPlane))
  MGMT_NET_COUNT=$(((TOTAL_NODES + MGMT_MAX_PER_NET - 1) / MGMT_MAX_PER_NET))
  local max_nets=64
  if ((MGMT_NET_COUNT > max_nets)); then
    echo "[ERR] Need $MGMT_NET_COUNT mgmt networks, but /16 with /22 supports max $max_nets."
    exit 1
  fi
  echo "[INFO] Mgmt split: TOTAL=$TOTAL_NODES, PER_NET=$MGMT_MAX_PER_NET, NETS=$MGMT_NET_COUNT"
}

echo "--- Phase 0: Preparation ---"
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    gen_node_config_minimal "$PlaneIndex" "$SatIndex"
  done
done

sharpd_flag=no
(( has_sharpd )) && sharpd_flag=yes

while IFS= read -r -d '' f; do
  tmp="$(mktemp)"
  awk -v sharpd_flag="$sharpd_flag" '
    /^ospfd=/   { print "ospfd=no"; next }
    /^sharpd=/  { print "sharpd=" sharpd_flag; next }
    /^staticd=/ { print "staticd=yes"; next }
    { print }
  ' "$f" > "$tmp" 2>/dev/null \
    && cat "$tmp" > "$f" 2>/dev/null || true
  rm -f "$tmp" 2>/dev/null || true
done < <(find "$CONFIG_DIR" -type f -path "*/frr/daemons" -print0 2>/dev/null || true)

mgmt_plan_init

for ((id = 0; id < MGMT_NET_COUNT; id++)); do
  net="$(mgmt_net_name "$id")"
  subnet="$(mgmt_subnet "$id")"
  gw="$(mgmt_gateway "$id")"

  if docker network inspect "$net" &>/dev/null; then
    cur=$(docker network inspect "$net" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')
    if [[ "$cur" != "$subnet" ]]; then
      echo "  [WARN] Recreating mgmt net $net ($cur -> $subnet)"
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

echo "--- Phase 1A: Creating Containers (Parallel=$DOCKER_JOBS) ---"
start_t=$(date +%s)
sem_init "$DOCKER_JOBS"

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    sem_acquire
    {
      task_create_node "$PlaneIndex" "$SatIndex"
      sem_release
    } &
  done
done
wait
sem_close
echo "  > Containers created in $(($(date +%s) - start_t))s."

echo "--- Phase 1B: Starting Containers (Parallel=$DOCKER_JOBS) ---"
start_t=$(date +%s)
sem_init "$DOCKER_JOBS"

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name="S${PlaneIndex}_${SatIndex}"
    sem_acquire
    {
      task_start_node "$c_name"
      sem_release
    } &
  done
done
wait
sem_close
echo "  > Containers started in $(($(date +%s) - start_t))s."

echo "--- Phase 1.5: Mapping PIDs ---"
while read -r name pid; do
  clean_name=${name#/}
  PID_MAP["$clean_name"]=$pid
done < <(
  docker ps -q -f "label=$FPM_LABEL_KEY=$FPM_LABEL_VALUE" -f "name=^/S" \
    | xargs -r -n 200 docker inspect --format '{{.Name}} {{.State.Pid}}'
)

echo "  > Mapped ${#PID_MAP[@]} PIDs."

echo "--- Phase 1C: Configuring Netns (Parallel=$NETNS_JOBS) ---"
start_t=$(date +%s)
sem_init "$NETNS_JOBS"

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name="S${PlaneIndex}_${SatIndex}"
    pid="${PID_MAP[$c_name]:-}"
    [[ -z "$pid" || "$pid" == "0" ]] && continue

    sem_acquire
    {
      task_setup_netns "$c_name" "$pid"
      sem_release
    } &
  done
done
wait
sem_close
echo "  > Netns configured in $(($(date +%s) - start_t))s."

echo "--- Phase 2: Skipping Inter-Container Links (veth disabled) ---"
: >"$OUTPUT_LINKFILE"
echo "PlaneNum, SatPerPlane, delay" >"$OUTPUT_CONSTELLATION"
echo "$PlaneNum, $SatPerPlane, $delay" >>"$OUTPUT_CONSTELLATION"

echo "--- Phase 3: Starting FRR (Parallel=$FRR_JOBS) ---"
start_t=$(date +%s)

FRR_FAIL_DIR="$(mktemp -d /tmp/frr_fail.XXXXXX)"

start_frr_task() {
  local c_name=$1
  if timeout 60 docker exec "$c_name" /usr/lib/frr/frrinit.sh start >/dev/null 2>&1; then
    return 0
  fi
  sleep 0.2
  if timeout 60 docker exec "$c_name" /usr/lib/frr/frrinit.sh start >/dev/null 2>&1; then
    return 0
  fi
  : >"$FRR_FAIL_DIR/$c_name"
  return 1
}

sem_init "$FRR_JOBS"
TOTAL=$((PlaneNum * SatPerPlane))
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name="S${PlaneIndex}_${SatIndex}"
    sem_acquire
    {
      start_frr_task "$c_name" || true
      sem_release
    } &
  done
done
wait
sem_close

FAIL_CNT=$(find "$FRR_FAIL_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')
COST=$(($(date +%s) - start_t))
if [[ "$FAIL_CNT" -eq 0 ]]; then
  echo "FRR: OK ($TOTAL/$TOTAL) in ${COST}s."
else
  echo "FRR: Failed ($FAIL_CNT/$TOTAL) in ${COST}s."
  echo "Failed list:"
  ls -1 "$FRR_FAIL_DIR" | sort
fi
rm -rf "$FRR_FAIL_DIR" >/dev/null 2>&1 || true

echo "############### MGMT-only topology is built (no inter-container veth) #################"
