#!/bin/bash
set -Eeuo pipefail

# ================= 配置区域 =================
# 建议把 Docker 相关并发压低；nsenter/ip/tc 可以相对更高
DOCKER_JOBS=${DOCKER_JOBS:-8}     # docker create/start/exec 并发（重点降低）
NETNS_JOBS=${NETNS_JOBS:-32}     # nsenter 配网络并发
LINK_JOBS=${LINK_JOBS:-32}       # 建链并发
FRR_JOBS=${FRR_JOBS:-16}         # 启 FRR 并发
ENABLE_DUMMY_DEFAULT=${ENABLE_DUMMY_DEFAULT:-1}
FRR_START_TIMEOUT_SEC=${FRR_START_TIMEOUT_SEC:-60}
FRR_STATUS_TIMEOUT_SEC=${FRR_STATUS_TIMEOUT_SEC:-20}
FRR_RETRY_ROUNDS=${FRR_RETRY_ROUNDS:-3}
FRR_RETRY_COOLDOWN_SEC=${FRR_RETRY_COOLDOWN_SEC:-3}
FRR_RETRY_JOBS=${FRR_RETRY_JOBS:-4}
FRR_FINAL_RETRY_JOBS=${FRR_FINAL_RETRY_JOBS:-1}
FRR_STATUS_JOBS=${FRR_STATUS_JOBS:-32}
FRR_HEALTH_RETRY_ROUNDS=${FRR_HEALTH_RETRY_ROUNDS:-3}
FRR_HEALTH_SETTLE_SEC=${FRR_HEALTH_SETTLE_SEC:-10}
FRR_INITIAL_HEALTH_SETTLE_SEC=${FRR_INITIAL_HEALTH_SETTLE_SEC:-30}

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network"
BASE_CONFIG_DIR="$NETWORK_DIR/config"

INSTANCE_NAME=${INSTANCE_NAME:-default}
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

# DOCKER_IMAGE="frr-ospf-nflood-nage-nkrnl:v2.0"
# DOCKER_IMAGE="frrouting/frr:latest"
DOCKER_IMAGE="${DOCKER_IMAGE:-frr-ospf-nflood-nage-nkrnl:v3.0}"
MGMT_SUBNET="10.255.0.0/16"
MGMT_GATEWAY="10.255.0.1"
FPM_LABEL_KEY="fpm"
DOCKER_LOG_DRIVER="${DOCKER_LOG_DRIVER:-none}"
WATCHFRR_DEBUG="${WATCHFRR_DEBUG:-false}"

# Root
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

echo "=== Building $PlaneNum x $SatPerPlane constellation ==="

mkdir -p /var/run/netns

# ================= 小工具：令牌桶并发控制 =================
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

debug_emit() {
  local hypothesis_id=$1
  local location=$2
  local msg=$3
  local data=${4:-{}}
  # #region debug-point A:emit
  DEBUG_SERVER_URL="${DEBUG_SERVER_URL:-http://127.0.0.1:7777/event}" \
  DEBUG_SESSION_ID="${DEBUG_SESSION_ID:-kernel-health-gate-stall}" \
  TS_MS=$(printf '%d' "${EPOCHREALTIME/./}"/1000 2>/dev/null || date +%s%3N) \
  bash -c '
    set +euo pipefail
    curl -fsS --max-time 2 -X POST "$DEBUG_SERVER_URL" \
      -H "Content-Type: application/json" \
      -d "{\"sessionId\":\"$DEBUG_SESSION_ID\",\"runId\":\"pre-fix\",\"hypothesisId\":\"$1\",\"location\":\"$2\",\"msg\":\"[DEBUG] $3\",\"data\":$4,\"ts\":$TS_MS}" \
      >/dev/null 2>&1
  ' _ "$hypothesis_id" "$location" "$msg" "$data" </dev/null >/dev/null 2>&1 &
  disown 2>/dev/null || true
  # #endregion
}

trap 'debug_emit "A" "build_constellation_parallel.sh:ERR" "shell ERR trap" "{\"line\":${LINENO},\"cmd\":\"${BASH_COMMAND//\"/\\\"}\"}"' ERR
trap 'debug_emit "A" "build_constellation_parallel.sh:EXIT" "shell EXIT trap" "{\"exit_code\":$?,\"line\":${LINENO}}"; cleanup' EXIT

# ================= Docker 命令：timeout + retry =================
docker_retry() {
  # 用法: docker_retry <timeout_sec> <tries> docker ...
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

# ================= 业务函数 =================
lo_ip_for() { echo "10.$1.$2.1"; }
node_id_for() { echo "S$1_$2"; }
container_name_for() { echo "${CONTAINER_NAME_PREFIX}$(node_id_for "$1" "$2")"; }

# 仅创建容器（不启动）：降低 daemon 在“run”里的耦合工作量
task_create_node() {
  local PlaneIndex=$1
  local SatIndex=$2
  local node_id
  node_id=$(node_id_for "$PlaneIndex" "$SatIndex")
  local container_name
  container_name=$(container_name_for "$PlaneIndex" "$SatIndex")
  local res_dir="$CONFIG_DIR/result/$container_name"

  mkdir -p "$res_dir"

  # 已存在则跳过 create（后面统一 start）
  if docker container inspect "$container_name" >/dev/null 2>&1; then
    return 0
  fi
  local net_id
  net_id=$(mgmt_id_for_node "$PlaneIndex" "$SatIndex")
  local mgmt_net
  mgmt_net=$(mgmt_net_name "$net_id")
  # create 比 run 更轻：不立即做太多工作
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

  # 如果已在运行，跳过
  local running
  running=$(docker inspect -f '{{.State.Running}}' "$container_name" 2>/dev/null || echo "false")
  if [[ "$running" == "true" ]]; then
    return 0
  fi

  docker_retry 60 5 start "$container_name" >/dev/null
}

# Phase 1C：只做 netns 操作，不再调用 docker（更稳）
task_setup_netns() {
  local PlaneIndex=$1
  local SatIndex=$2
  local pid=$3

  if [ ! -e "/var/run/netns/$pid" ]; then
    ln -sf "/proc/$pid/ns/net" "/var/run/netns/$pid"
  fi

  local dummy_ip
  dummy_ip=$(lo_ip_for "$PlaneIndex" "$SatIndex")

  # 从容器名解析 plane/sat 后：
    local net_id
    net_id=$(mgmt_id_for_node "$PlaneIndex" "$SatIndex")
    local gw
    gw=$(mgmt_gateway "$net_id")

    if [[ "$ENABLE_DUMMY_DEFAULT" == "1" ]]; then
      nsenter -t "$pid" -n sh -c "
      ip route del default 2>/dev/null || true
      ip route add ${gw}/32 dev eth0 2>/dev/null || true
      ip link add dummy0 type dummy 2>/dev/null || true
      ip addr add $dummy_ip/32 dev lo 2>/dev/null || true
      ip link set dummy0 up 2>/dev/null || true
      ip route add default dev dummy0 src $dummy_ip 2>/dev/null || true
      "
    else
      nsenter -t "$pid" -n sh -c "
      ip route del default 2>/dev/null || true
      ip route add ${gw}/32 dev eth0 2>/dev/null || true
      ip addr add $dummy_ip/32 dev lo 2>/dev/null || true
      ip link del dummy0 2>/dev/null || true
      "
    fi
}

# 链路建立（保留你的逻辑，增强 tc replace）
declare -A PID_MAP
declare -A IP_CACHE
task_build_link() {
  local c1=$1
  local c2=$2
  local lat="${3%ms}"

  [[ -z "$lat" ]] && { echo "  [ERR] Missing latency for $c1 <-> $c2"; return 1; }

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
      tc qdisc replace dev $veth1 root netem delay ${lat}ms
    " || true

    nsenter -t "$pid2" -n sh -c "
      ip addr add $ip2 dev $veth2 2>/dev/null || true
      ip link set $veth2 up
      tc qdisc replace dev $veth2 root netem delay ${lat}ms
    " || true

    # 并发写文件会抖动：这里先写临时文件（更稳）
    echo "$veth1" >> "$OUTPUT_LINKFILE.tmp"
  fi
}

# ===== Mgmt 网络拆分参数 =====
# 保留前面根据 instance 推导出的管理网前缀，避免把实例化拓扑错误地落回固定 frr-mgmt。
MGMT_SLICE_PREFIX=22                 # 固定用 /22 切片：每网 1022 usable IP
MGMT_MAX_PER_NET=${MGMT_MAX_PER_NET:-900}  # 每个 mgmt 网络最多容器数（<1024，留余量）
MGMT_NET_START_ID=${MGMT_NET_START_ID:-}

mgmt_net_name() { local id=$1; ((id==0)) && echo "$MGMT_NET_PREFIX" || echo "${MGMT_NET_PREFIX}-${id}"; }
mgmt_global_id() { local id=$1; echo $((MGMT_NET_START_ID + id)); }
mgmt_third_octet() { local id=$1; echo $((id*4)); }  # /22 => 第三段步进4：0,4,8...
mgmt_subnet() { local id=$1; local third=$(mgmt_third_octet "$(mgmt_global_id "$id")"); echo "10.255.${third}.0/22"; }
mgmt_gateway() { local id=$1; local third=$(mgmt_third_octet "$(mgmt_global_id "$id")"); echo "10.255.${third}.1"; }

# 依据 (plane,sat) 计算全局序号，再映射到 mgmt 网络 id
mgmt_id_for_node() {
  local plane=$1 sat=$2
  local idx=$(( (plane-1)*SatPerPlane + (sat-1) ))
  echo $(( idx / MGMT_MAX_PER_NET ))
}

mgmt_plan_init() {
  TOTAL_NODES=$((PlaneNum * SatPerPlane))
  MGMT_NET_COUNT=$(( (TOTAL_NODES + MGMT_MAX_PER_NET - 1) / MGMT_MAX_PER_NET ))
  local max_nets=64   # 10.255.0.0/16 以 /22 最多 64 段
  if (( MGMT_NET_COUNT > max_nets )); then
    echo "[ERR] Need $MGMT_NET_COUNT mgmt networks, but /16 with /22 supports max $max_nets."
    exit 1
  fi
  echo "[INFO] Mgmt split: TOTAL=$TOTAL_NODES, PER_NET=$MGMT_MAX_PER_NET, NETS=$MGMT_NET_COUNT"
}

mgmt_collect_used_ids() {
  docker network ls --format '{{.Name}}' | while read -r net; do
    [[ -z "$net" ]] && continue
    local subnet
    subnet=$(docker network inspect "$net" -f '{{if .IPAM.Config}}{{(index .IPAM.Config 0).Subnet}}{{end}}' 2>/dev/null || true)
    if [[ "$subnet" =~ ^10\.255\.([0-9]+)\.0/22$ ]]; then
      local third="${BASH_REMATCH[1]}"
      if (( third % 4 == 0 )); then
        echo $((third / 4))
      fi
    fi
  done | sort -n | uniq
}

mgmt_select_start_id() {
  local max_nets=64
  if [[ -n "${MGMT_NET_START_ID}" ]]; then
    if ! [[ "$MGMT_NET_START_ID" =~ ^[0-9]+$ ]]; then
      echo "[ERR] MGMT_NET_START_ID must be an integer, got '$MGMT_NET_START_ID'."
      exit 1
    fi
    if (( MGMT_NET_START_ID + MGMT_NET_COUNT > max_nets )); then
      echo "[ERR] MGMT_NET_START_ID=$MGMT_NET_START_ID leaves insufficient /22 slots for $MGMT_NET_COUNT mgmt networks."
      exit 1
    fi
    return
  fi

  if [[ "$INSTANCE_NAME" == "default" ]]; then
    MGMT_NET_START_ID=0
    return
  fi

  mapfile -t used_ids < <(mgmt_collect_used_ids)
  local start
  for ((start=1; start+MGMT_NET_COUNT<=max_nets; start++)); do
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

  echo "[ERR] Could not find $MGMT_NET_COUNT contiguous free /22 mgmt network slots under 10.255.0.0/16."
  exit 1
}

# ================= Phase 0: Preparation =================
echo "--- Phase 0: Preparation ---"
mkdir -p "$CONFIG_DIR"
python3 "$NETWORK_DIR/ipConfigFile_gen.py" "$PlaneNum" "$SatPerPlane" "$CONFIG_DIR"
python3 "$NETWORK_DIR/frrConfigFile_gen.py" "$PlaneNum" "$SatPerPlane" "$CONFIG_DIR"

# Mgmt 网络：建议 internal + 关闭 masquerade（降低 iptables 压力）
mgmt_plan_init
mgmt_select_start_id
echo "[INFO] Mgmt start slot: ${MGMT_NET_START_ID}"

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

# cache IP conf
echo "  - Caching IP configurations..."
while read -r veth_name ip_addr; do
  [[ -z "${veth_name:-}" ]] && continue
  IP_CACHE["$veth_name"]=$ip_addr
done < <(find "$CONFIG_DIR" -name "veth_ip.conf" -print0 | xargs -0 cat | grep -v "^#" || true)

# ================= Phase 1A: docker create (low parallel) =================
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

# ================= Phase 1B: docker start (low parallel) =================
echo "--- Phase 1B: Starting Containers (Parallel=$DOCKER_JOBS) ---"
start_t=$(date +%s)
sem_init "$DOCKER_JOBS"

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name="$(container_name_for "$PlaneIndex" "$SatIndex")"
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

# ================= Phase 1.5: Mapping PIDs (batched inspect) =================
echo "--- Phase 1.5: Mapping PIDs ---"
# 注意：大规模时必须分批 inspect
while read -r name pid; do
  clean_name=${name#/}
  node_id=${clean_name#${CONTAINER_NAME_PREFIX}}
  PID_MAP["$node_id"]=$pid
done < <(
  docker ps -q -f "label=$FPM_LABEL_KEY=$FPM_LABEL_VALUE" -f "name=^/${CONTAINER_NAME_PREFIX}S" \
  | xargs -r -n 200 docker inspect --format '{{.Name}} {{.State.Pid}}'
)

echo "  > Mapped ${#PID_MAP[@]} PIDs."

# ================= Phase 1C: netns setup (higher parallel, no docker calls) =================
echo "--- Phase 1C: Configuring Netns (Parallel=$NETNS_JOBS) ---"
start_t=$(date +%s)
sem_init "$NETNS_JOBS"

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    node_id="$(node_id_for "$PlaneIndex" "$SatIndex")"
    pid="${PID_MAP[$node_id]:-}"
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

# ================= Phase 2: Building Links =================
echo "--- Phase 2: Building Links (Parallel=$LINK_JOBS) ---"
start_t=$(date +%s)
: > "$OUTPUT_LINKFILE.tmp"
echo "PlaneNum, SatPerPlane, delay" > "$OUTPUT_CONSTELLATION"
echo "$PlaneNum, $SatPerPlane, $delay" >> "$OUTPUT_CONSTELLATION"

sem_init "$LINK_JOBS"

# Inner Orbit
for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c1="$(node_id_for "$PlaneIndex" "$SatIndex")"
    if [[ $SatIndex -eq 1 && $SatPerPlane -gt 1 ]]; then
      c2="$(node_id_for "$PlaneIndex" "$SatPerPlane")"
    else
      c2="$(node_id_for "$PlaneIndex" "$((SatIndex-1))")"
    fi

    [[ -z "${PID_MAP[$c1]:-}" || -z "${PID_MAP[$c2]:-}" ]] && continue
    sem_acquire
    { task_build_link "$c1" "$c2" "$delay"; sem_release; } &
  done
done

# Inter Orbit
for SatIndex in $(seq 1 "$SatPerPlane"); do
  for PlaneIndex in $(seq 1 "$PlaneNum"); do
    c1="$(node_id_for "$PlaneIndex" "$SatIndex")"
    if [[ $PlaneIndex -eq 1 && $PlaneNum -gt 1 ]]; then
      c2="$(node_id_for "$PlaneNum" "$SatIndex")"
    else
      c2="$(node_id_for "$((PlaneIndex-1))" "$SatIndex")"
    fi

    [[ -z "${PID_MAP[$c1]:-}" || -z "${PID_MAP[$c2]:-}" ]] && continue
    sem_acquire
    { task_build_link "$c1" "$c2" "$delay"; sem_release; } &
  done
done

wait
sem_close

# 汇总 linkfile（避免并发 >> 的抖动/乱序）
sort -u "$OUTPUT_LINKFILE.tmp" > "$OUTPUT_LINKFILE"
rm -f "$OUTPUT_LINKFILE.tmp"

echo "  > Links built in $(($(date +%s) - start_t))s."
debug_emit "A" "build_constellation_parallel.sh:links_built" "phase 2 done, entering phase 3" "{\"total\":${TOTAL:-0}}"

# ================= Phase 3: Starting FRR =================
# echo "--- Phase 3: Starting FRR (Parallel=$FRR_JOBS) ---"
# start_t=$(date +%s)
# sem_init "$FRR_JOBS"

# for PlaneIndex in $(seq 1 "$PlaneNum"); do
#   for SatIndex in $(seq 1 "$SatPerPlane"); do
#     c_name="S${PlaneIndex}_${SatIndex}"
#     sem_acquire
#     { start_frr_task "$c_name"; sem_release; } &
#   done
# done
# wait
# sem_close
# echo "  > FRR started in $(($(date +%s) - start_t))s."
# ================= Phase 3: Starting FRR =================
echo "--- Phase 3: Starting FRR (Parallel=$FRR_JOBS) ---"
start_t=$(date +%s)

# 临时目录记录失败的容器（避免并发输出混乱）
FRR_FAIL_DIR="$(mktemp -d /tmp/frr_fail.XXXXXX)"
trap 'rm -rf "$FRR_FAIL_DIR" >/dev/null 2>&1 || true' EXIT
declare -a ROUND_FAILS=()
declare -a ROUND_UNHEALTHY=()

start_frr_task() {
  local c_name=$1

  # 这里只做一轮 start，避免在全量并发最拥挤时对单节点死磕重试。
  timeout "$FRR_START_TIMEOUT_SEC" docker exec "$c_name" /usr/lib/frr/frrinit.sh start >/dev/null 2>&1
}

check_frr_healthy() {
  local c_name=$1
  local status
  if ! status="$(timeout "$FRR_STATUS_TIMEOUT_SEC" docker exec "$c_name" /usr/lib/frr/frrinit.sh status 2>&1)"; then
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
  local c_name
  for c_name in "${nodes[@]}"; do
    sem_acquire
    {
      if ! start_frr_task "$c_name"; then
        : > "$FRR_FAIL_DIR/$c_name"
      fi
      sem_release
    } &
  done
  wait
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
  # #region debug-point A:health-check-start
  debug_emit "A" "build_constellation_parallel.sh:run_frr_health_check:start" "health check round start" "{\"round\":\"${round_label}\",\"nodes\":${#nodes[@]},\"jobs\":${jobs}}"
  # #endregion
  sem_init "$jobs"
  local c_name
  for c_name in "${nodes[@]}"; do
    sem_acquire
    {
      if ! check_frr_healthy "$c_name"; then
        : > "$FRR_FAIL_DIR/$c_name"
      fi
      sem_release
    } &
  done
  # #region debug-point A:health-check-before-wait
  debug_emit "A" "build_constellation_parallel.sh:run_frr_health_check:before_wait" "health check entering wait" "{\"round\":\"${round_label}\",\"nodes\":${#nodes[@]}}"
  # #endregion
  wait
  # #region debug-point A:health-check-after-wait
  debug_emit "A" "build_constellation_parallel.sh:run_frr_health_check:after_wait" "health check wait completed" "{\"round\":\"${round_label}\"}"
  # #endregion
  sem_close
  mapfile -t ROUND_UNHEALTHY < <(find "$FRR_FAIL_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort)
  # #region debug-point A:health-check-after-map
  debug_emit "A" "build_constellation_parallel.sh:run_frr_health_check:after_map" "health check collected unhealthy set" "{\"round\":\"${round_label}\",\"unhealthy\":${#ROUND_UNHEALTHY[@]}}"
  # #endregion

  if (( ${#ROUND_UNHEALTHY[@]} == 0 )); then
    echo "  > FRR health check ${round_label}: all healthy"
  else
    echo "  > FRR health check ${round_label}: unhealthy=${#ROUND_UNHEALTHY[@]}"
    print_name_list "${ROUND_UNHEALTHY[@]}"
  fi
}

TOTAL=$((PlaneNum * SatPerPlane))
declare -a ALL_CONTAINERS=()

for PlaneIndex in $(seq 1 "$PlaneNum"); do
  for SatIndex in $(seq 1 "$SatPerPlane"); do
    c_name="$(container_name_for "$PlaneIndex" "$SatIndex")"
    ALL_CONTAINERS+=("$c_name")
  done
done
run_frr_start_round "1" "$FRR_JOBS" "${ALL_CONTAINERS[@]}"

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

run_frr_health_check "all" "$FRR_STATUS_JOBS" "${ALL_CONTAINERS[@]}"
declare -a FINAL_UNHEALTHY=("${ROUND_UNHEALTHY[@]}")

# #region debug-point E:post-health-check
debug_emit "E" "build_constellation_parallel.sh:post_health_check" "post health-check branch selection" "{\"final_unhealthy\":${#FINAL_UNHEALTHY[@]}}"
# #endregion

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

FAIL_CNT=${#FINAL_UNHEALTHY[@]}
COST=$(($(date +%s) - start_t))

if [[ "$FAIL_CNT" -eq 0 ]]; then
  echo "FRR: OK ($TOTAL/$TOTAL) in ${COST}s."
else
  echo "FRR: Failed ($FAIL_CNT/$TOTAL) in ${COST}s."
  echo "Failed list:"
  print_name_list "${FINAL_UNHEALTHY[@]}"
  exit 1
fi

if [[ "$ENABLE_DUMMY_DEFAULT" == "1" ]]; then
  echo "############### NET is built (FRR+FPM+dummy) #################"
else
  echo "############### NET is built (FRR+FPM) #################"
fi
debug_emit "A" "build_constellation_parallel.sh:net_built" "build success path reached" "{}"
