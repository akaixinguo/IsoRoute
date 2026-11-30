#!/bin/bash
set -Eeuo pipefail

DOCKER_JOBS=${DOCKER_JOBS:-8}
NETNS_JOBS=${NETNS_JOBS:-32}
LINK_JOBS=${LINK_JOBS:-32}
FRR_JOBS=${FRR_JOBS:-16}

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network"
BASE_CONFIG_DIR="$NETWORK_DIR/config"

DOCKER_IMAGE="frr-ospf-nflood-nage-nkrnl:v3.0"
# DOCKER_IMAGE="frrouting/frr:latest"
# DOCKER_IMAGE="quay.io/frrouting/frr:9.1.3"
DOCKER_LOG_DRIVER="${DOCKER_LOG_DRIVER:-none}"
WATCHFRR_DEBUG="${WATCHFRR_DEBUG:-false}"
INSTANCE_NAME=${INSTANCE_NAME:-default}
FPM_LABEL_KEY=${FPM_LABEL_KEY:-"fpm"}
MGMT_BASE=${MGMT_BASE:-"10.255"}

if [[ "$INSTANCE_NAME" == "default" ]]; then
  CONTAINER_NAME_PREFIX=${CONTAINER_NAME_PREFIX:-""}
  MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"frr-mgmt"}
  FPM_LABEL_VALUE=${FPM_LABEL_VALUE:-"enabled"}
  CONFIG_DIR=${CONFIG_DIR:-"$BASE_CONFIG_DIR"}
else
  CONTAINER_NAME_PREFIX=${CONTAINER_NAME_PREFIX:-"${INSTANCE_NAME}-"}
  MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"frr-mgmt-${INSTANCE_NAME}"}
  FPM_LABEL_VALUE=${FPM_LABEL_VALUE:-"$INSTANCE_NAME"}
  CONFIG_DIR=${CONFIG_DIR:-"$BASE_CONFIG_DIR/$INSTANCE_NAME"}
fi

OUTPUT_LINKFILE="$CONFIG_DIR/veth_links.txt"
OUTPUT_CONSTELLATION="$CONFIG_DIR/constellation.conf"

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

echo "=== Building $PlaneNum x $SatPerPlane constellation (netonly) ==="
echo "[INFO] instance=$INSTANCE_NAME container_prefix=${CONTAINER_NAME_PREFIX:-<none>} mgmt_prefix=$MGMT_NET_PREFIX mgmt_base=$MGMT_BASE label=$FPM_LABEL_KEY=$FPM_LABEL_VALUE"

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

cleanup() {
  sem_close
}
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
      echo "  [ERR] docker $* failed after $tries tries"
      return 1
    fi
    sleep 0.2
    ((i++))
  done
}

lo_ip_for() { echo "10.$1.$2.1"; }
node_id_for() { echo "S$1_$2"; }
container_name_for() { echo "${CONTAINER_NAME_PREFIX}$(node_id_for "$1" "$2")"; }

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
    --log-driver="$DOCKER_LOG_DRIVER" \
    --privileged \
    --name="$container_name" \
    --network "$mgmt_net" \
    --entrypoint /bin/sh \
    -e watchfrr_debug="$WATCHFRR_DEBUG" \
    --label "$FPM_LABEL_KEY=$FPM_LABEL_VALUE" \
    -v "$CONFIG_DIR/$node_id/frr:/etc/frr" \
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
    " >/dev/null 2>&1 || true
}

declare -A PID_MAP
declare -A IP_CACHE

MGMT_SLICE_PREFIX=22
MGMT_MAX_PER_NET=${MGMT_MAX_PER_NET:-900}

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
  if (( MGMT_SLICE_PREFIX < 16 || MGMT_SLICE_PREFIX > 30 )); then
    echo "[ERR] Invalid MGMT_SLICE_PREFIX=$MGMT_SLICE_PREFIX (expected 16..30)."
    exit 1
  fi
  local pool_size=$((1 << (32 - MGMT_SLICE_PREFIX)))
  local usable=$((pool_size - 3))
  if (( MGMT_MAX_PER_NET > usable )); then
    echo "[ERR] MGMT_MAX_PER_NET=$MGMT_MAX_PER_NET exceeds subnet capacity: /$MGMT_SLICE_PREFIX provides $usable usable IPv4s."
    echo "      Fix: lower MGMT_MAX_PER_NET (e.g. 900), or change MGMT_SLICE_PREFIX+mgmt_subnet() to a larger subnet."
    exit 1
  fi
  MGMT_NET_COUNT=$(( (TOTAL_NODES + MGMT_MAX_PER_NET - 1) / MGMT_MAX_PER_NET ))
  local max_nets=64
  if (( MGMT_NET_COUNT > max_nets )); then
    echo "[ERR] Need $MGMT_NET_COUNT mgmt networks, but /16 with /22 supports max $max_nets."
    exit 1
  fi
  echo "[INFO] Mgmt split: TOTAL=$TOTAL_NODES, PER_NET=$MGMT_MAX_PER_NET, NETS=$MGMT_NET_COUNT"
}

echo "--- Phase 0: Preparation ---"
python3 "$NETWORK_DIR/ipConfigFile_gen.py" "$PlaneNum" "$SatPerPlane" "$CONFIG_DIR"
python3 "$NETWORK_DIR/frrConfigFile_gen.py" "$PlaneNum" "$SatPerPlane" "$CONFIG_DIR"

while IFS= read -r -d '' f; do
  tmp="$(mktemp)"
  awk 'BEGIN{done=0} /^ospfd=/{print "ospfd=no"; done=1; next} {print} END{}' "$f" > "$tmp" 2>/dev/null \
    && cat "$tmp" > "$f" 2>/dev/null || true
  rm -f "$tmp" 2>/dev/null || true
done < <(find "$CONFIG_DIR" -type f -path "*/frr/daemons" -print0 2>/dev/null || true)

mgmt_plan_init

for ((id=0; id<MGMT_NET_COUNT; id++)); do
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

echo "  - Caching IP configurations..."
while read -r veth_name ip_addr; do
  [[ -z "${veth_name:-}" ]] && continue
  IP_CACHE["$veth_name"]=$ip_addr
done < <(find "$CONFIG_DIR" -name "veth_ip.conf" -print0 | xargs -0 cat | grep -v "^#" || true)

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
    c_name=$(container_name_for "$PlaneIndex" "$SatIndex")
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
  docker ps -q -f "label=$FPM_LABEL_KEY=$FPM_LABEL_VALUE" \
  | xargs -r -n 200 docker inspect --format '{{.Name}} {{.State.Pid}}'
)

echo "  > Mapped ${#PID_MAP[@]} PIDs."

echo "--- Phase 1C: Configuring Netns (Parallel=$NETNS_JOBS) ---"
start_t=$(date +%s)
sem_init "$NETNS_JOBS"

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name=$(container_name_for "$PlaneIndex" "$SatIndex")
    pid="${PID_MAP[$c_name]:-}"
    [[ -z "$pid" || "$pid" == "0" ]] && continue

    sem_acquire
    {
      task_setup_netns "$PlaneIndex" "$SatIndex" "$pid"
      sem_release
    } &
  done
done
wait
sem_close
echo "  > Netns configured in $(($(date +%s) - start_t))s."

echo "--- Phase 2: Building Links (Parallel=$LINK_JOBS) ---"
start_t=$(date +%s)
: > "$OUTPUT_LINKFILE.tmp"
echo "PlaneNum, SatPerPlane, delay" > "$OUTPUT_CONSTELLATION"
echo "$PlaneNum, $SatPerPlane, $delay" >> "$OUTPUT_CONSTELLATION"

EDGE_LIST=$(mktemp /tmp/veth_edges.XXXXXX)
DEL_DIR=$(mktemp -d /tmp/veth_del.XXXXXX)
CFG_DIR=$(mktemp -d /tmp/veth_cfg.XXXXXX)
TC_DIR=$(mktemp -d /tmp/veth_tc.XXXXXX)

declare -A DEL_BATCH

ensure_del_batch() {
  local pid=$1
  local f=${DEL_BATCH[$pid]:-}
  if [[ -z "${f// }" ]]; then
    f="$DEL_DIR/${pid}.batch"
    DEL_BATCH["$pid"]="$f"
  fi
  echo "$f"
}

lat="${delay%ms}"

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    node1=$(node_id_for "$PlaneIndex" "$SatIndex")
    c1=$(container_name_for "$PlaneIndex" "$SatIndex")
    if [[ $SatIndex -eq 1 && $SatPerPlane -gt 1 ]]; then
      node2=$(node_id_for "$PlaneIndex" "$SatPerPlane")
      c2=$(container_name_for "$PlaneIndex" "$SatPerPlane")
    else
      node2=$(node_id_for "$PlaneIndex" "$((SatIndex-1))")
      c2=$(container_name_for "$PlaneIndex" "$((SatIndex-1))")
    fi

    pid1=${PID_MAP[$c1]:-}
    pid2=${PID_MAP[$c2]:-}
    [[ -z "${pid1// }" || -z "${pid2// }" ]] && continue

    veth1="v${node1}_${node2}"
    veth2="v${node2}_${node1}"
    ip1=${IP_CACHE[$veth1]:-}
    ip2=${IP_CACHE[$veth2]:-}
    [[ -z "${ip1// }" || -z "${ip2// }" ]] && continue

    echo "$pid1 $pid2 $veth1 $veth2 $ip1 $ip2" >> "$EDGE_LIST"
    f1=$(ensure_del_batch "$pid1")
    f2=$(ensure_del_batch "$pid2")
    echo "link del $veth1" >> "$f1"
    echo "link del $veth2" >> "$f2"
  done
done

for SatIndex in $(seq 1 "$SatPerPlane"); do
  for PlaneIndex in $(seq 1 "$PlaneNum"); do
    node1=$(node_id_for "$PlaneIndex" "$SatIndex")
    c1=$(container_name_for "$PlaneIndex" "$SatIndex")
    if [[ $PlaneIndex -eq 1 && $PlaneNum -gt 1 ]]; then
      node2=$(node_id_for "$PlaneNum" "$SatIndex")
      c2=$(container_name_for "$PlaneNum" "$SatIndex")
    else
      node2=$(node_id_for "$((PlaneIndex-1))" "$SatIndex")
      c2=$(container_name_for "$((PlaneIndex-1))" "$SatIndex")
    fi

    pid1=${PID_MAP[$c1]:-}
    pid2=${PID_MAP[$c2]:-}
    [[ -z "${pid1// }" || -z "${pid2// }" ]] && continue

    veth1="v${node1}_${node2}"
    veth2="v${node2}_${node1}"
    ip1=${IP_CACHE[$veth1]:-}
    ip2=${IP_CACHE[$veth2]:-}
    [[ -z "${ip1// }" || -z "${ip2// }" ]] && continue

    echo "$pid1 $pid2 $veth1 $veth2 $ip1 $ip2" >> "$EDGE_LIST"
    f1=$(ensure_del_batch "$pid1")
    f2=$(ensure_del_batch "$pid2")
    echo "link del $veth1" >> "$f1"
    echo "link del $veth2" >> "$f2"
  done
done

task_run_ip_batch() {
  local pid=$1
  local file=$2
  [[ -s "$file" ]] || return 0
  ip -force -n "$pid" -batch "$file" >/dev/null 2>&1 || true
}

sem_init "$LINK_JOBS"
for pid in "${!DEL_BATCH[@]}"; do
  sem_acquire
  { task_run_ip_batch "$pid" "${DEL_BATCH[$pid]}"; sem_release; } &
done
wait
sem_close

task_create_edge() {
  local pid1=$1
  local pid2=$2
  local veth1=$3
  local veth2=$4
  ip -n "$pid1" link add "$veth1" type veth peer name "$veth2" netns "$pid2" >/dev/null 2>&1 || return 1
  return 0
}

sem_init "$LINK_JOBS"
while read -r pid1 pid2 veth1 veth2 ip1 ip2; do
  sem_acquire
  {
    if task_create_edge "$pid1" "$pid2" "$veth1" "$veth2"; then
      f1="$CFG_DIR/${pid1}.batch"
      f2="$CFG_DIR/${pid2}.batch"
      echo "addr add $ip1 dev $veth1" >> "$f1"
      echo "link set dev $veth1 up" >> "$f1"
      echo "addr add $ip2 dev $veth2" >> "$f2"
      echo "link set dev $veth2 up" >> "$f2"

      if [[ -n "${lat// }" && "$lat" != "0" ]]; then
        echo "$veth1" >> "$TC_DIR/${pid1}.list"
        echo "$veth2" >> "$TC_DIR/${pid2}.list"
      fi

      echo "$veth1" >> "$OUTPUT_LINKFILE.tmp"
    fi
    sem_release
  } &
done < "$EDGE_LIST"
wait
sem_close

sem_init "$LINK_JOBS"
for file in "$CFG_DIR"/*.batch; do
  [[ -e "$file" ]] || continue
  pid=${file##*/}
  pid=${pid%.batch}
  sem_acquire
  { task_run_ip_batch "$pid" "$file"; sem_release; } &
done
wait
sem_close

task_apply_tc_list() {
  local pid=$1
  local file=$2
  [[ -s "$file" ]] || return 0
  sort -u "$file" -o "$file" || true
  ip netns exec "$pid" sh -c "while read -r dev; do tc qdisc replace dev \"\$dev\" root netem delay ${lat}ms 2>/dev/null || true; done < \"$file\"" || true
}

if [[ -n "${lat// }" && "$lat" != "0" ]]; then
  sem_init "$LINK_JOBS"
  for file in "$TC_DIR"/*.list; do
    [[ -e "$file" ]] || continue
    pid=${file##*/}
    pid=${pid%.list}
    sem_acquire
    { task_apply_tc_list "$pid" "$file"; sem_release; } &
  done
  wait
  sem_close
fi

rm -f "$EDGE_LIST" || true
rm -rf "$DEL_DIR" "$CFG_DIR" "$TC_DIR" || true

sort -u "$OUTPUT_LINKFILE.tmp" > "$OUTPUT_LINKFILE"
rm -f "$OUTPUT_LINKFILE.tmp"

echo "  > Links built in $(($(date +%s) - start_t))s."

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
  : > "$FRR_FAIL_DIR/$c_name"
  return 1
}

sem_init "$FRR_JOBS"
TOTAL=$((PlaneNum * SatPerPlane))
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name=$(container_name_for "$PlaneIndex" "$SatIndex")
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

echo "############### NET is built (FRR, ospfd disabled) #################"
