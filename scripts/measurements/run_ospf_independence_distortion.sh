#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_ospf_independence_distortion.sh [OUT_DIR]
  sudo ./run_ospf_independence_distortion.sh --check

环境变量:
  SCALES=50,100,200,500     要测试的背景节点数量（每个节点独立创建 FRR 容器）
  REPEATS=1                 每个规模重复次数
  BUILD_ONLY=0              仅建场并保留拓扑，不执行主实验循环
  OBS_SIZE=66               观测域节点数，默认 66
  OBS_TOPOLOGY=grid         观测域拓扑，默认 grid
  OBS_GRID_ROWS=3           观测域网格行数，默认 3
  OBS_GRID_COLS=22          观测域网格列数，默认 22
  OBS_STATIC_ROUTES=1500    每个观测节点注入的 static /24 数量
  SETTLE_SEC=15             启动完成后的额外静置时间
  READY_TIMEOUT_SEC=180     观测域首轮收敛等待上限
  MEASURE_MAX_SEC=90        单次测量最大时长
  IDLE_MS=4000              观测域安装事件 idle 超时
  PING_INTERVAL=0.01        持续 ping 的间隔秒
  PRE_FAULT_SEC=2           bpftrace READY 后到故障注入的等待时间
  IMAGE=quay.io/frrouting/frr:9.1.3
  PREFIX=oidexp             容器/标签名前缀
  CREATE_JOBS=8             容器创建并发
  START_JOBS=8              容器启动并发
  FRR_JOBS=16               FRR 启动并发
  DOCKER_TIMEOUT=60         docker 单次超时秒数

说明:
  1. 固定 1 个 66 节点观测域（默认 3x22 网格，代表三个相邻轨道），持续发 ping。
  2. 每个观测节点默认注入 1500 条 static /24，并通过 `redistribute static` 进入 OSPF。
  3. 背景侧按 SCALES 仅创建同等数量的独立 FRR 容器节点，不建背景链路拓扑，也不启用 OSPF/static 注入。
  4. 在观测域中心链路触发故障，采集:
     - 收敛时间: 故障注入到观测域最后一条 fib_table_insert 的时间
     - 黑洞窗口: ping 中断到首次恢复的时长
     - control-data lag CDF: zebra/zebra_dplane 的 sendmsg/sendmmsg 到 fib_table_insert 的序配对差值

输出:
  OUT_DIR/summary.csv
  OUT_DIR/scale_<N>/run_<R>/
    meta.env
    bpftrace.raw
    bpftrace.err
    ping.raw
    measure.bt
    summary.csv
    lag_pairs.csv
    lag_cdf.csv
    ping_summary.csv
    ...
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PARSER="$SCRIPT_DIR/parse_ospf_independence_results.py"

OUT_DIR="${1:-/tmp/ospf_independence_$(date +%Y%m%d_%H%M%S)}"
SCALES="${SCALES:-50,100,200,500}"
REPEATS="${REPEATS:-1}"
BUILD_ONLY="${BUILD_ONLY:-0}"
OBS_SIZE="${OBS_SIZE:-66}"
BG_SIZE="${BG_SIZE:-1}"
OBS_TOPOLOGY="${OBS_TOPOLOGY:-grid}"
OBS_GRID_ROWS="${OBS_GRID_ROWS:-3}"
OBS_GRID_COLS="${OBS_GRID_COLS:-22}"
OBS_PING_SRC="${OBS_PING_SRC:-}"
OBS_PING_DST="${OBS_PING_DST:-}"
OBS_FAULT_A="${OBS_FAULT_A:-}"
OBS_FAULT_B="${OBS_FAULT_B:-}"
OBS_STATIC_ROUTES="${OBS_STATIC_ROUTES:-1500}"
SETTLE_SEC="${SETTLE_SEC:-15}"
READY_TIMEOUT_SEC="${READY_TIMEOUT_SEC:-180}"
MEASURE_MAX_SEC="${MEASURE_MAX_SEC:-90}"
IDLE_MS="${IDLE_MS:-4000}"
PING_INTERVAL="${PING_INTERVAL:-0.01}"
PRE_FAULT_SEC="${PRE_FAULT_SEC:-2}"
IMAGE="${IMAGE:-quay.io/frrouting/frr:9.1.3}"
PREFIX="${PREFIX:-oidexp}"
CREATE_JOBS="${CREATE_JOBS:-8}"
START_JOBS="${START_JOBS:-8}"
FRR_JOBS="${FRR_JOBS:-16}"
DOCKER_TIMEOUT="${DOCKER_TIMEOUT:-60}"
KEEP_TOPOLOGY="${KEEP_TOPOLOGY:-0}"
CLEANUP_WAIT_SEC="${CLEANUP_WAIT_SEC:-180}"
CLEANUP_POLL_SEC="${CLEANUP_POLL_SEC:-1}"
TOPO_STAGE_STATUS_FILE="${TOPO_STAGE_STATUS_FILE:-}"

LABEL_KEY="ospf.independence"
LABEL_VAL="$PREFIX"
WORK_ROOT="$OUT_DIR/work"
SUMMARY_CSV="$OUT_DIR/summary.csv"

CURRENT_SCALE_DIR=""
CURRENT_RUN_DIR=""
CURRENT_CONFIG_DIR=""
CURRENT_BT_RAW=""
CURRENT_BT_ERR=""
CURRENT_PING_RAW=""
CURRENT_BT_PROGRAM=""
CURRENT_PING_PID=""
CURRENT_READY=0

declare -Ag NODE_LOOP=()
declare -Ag NODE_IFS=()
declare -Ag NODE_PID=()
declare -Ag OBS_NODE_IDX=()
declare -ag ALL_NODES=()
declare -ag OBS_NODES=()
declare -ag OBS_NS=()
declare -ag ALL_LINK_LINES=()

FAULT_NODE_A=""
FAULT_NODE_B=""
FAULT_DEV_A=""
FAULT_DEV_B=""
FAULT_PID_A=""
FAULT_PID_B=""
LINK_SEQ=0

SEM_FD=9
SEM_FIFO=""

sem_init() {
  local n="$1"
  SEM_FIFO="$(mktemp -u /tmp/oid.sem.XXXXXX)"
  mkfifo "$SEM_FIFO"
  exec {SEM_FD}<>"$SEM_FIFO"
  rm -f "$SEM_FIFO"
  local i
  for ((i = 0; i < n; i++)); do
    echo >&"$SEM_FD"
  done
}

sem_acquire() { read -r -u "$SEM_FD"; }
sem_release() { echo >&"$SEM_FD"; }
sem_close() { exec {SEM_FD}>&- || true; }

log() {
  printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"
}

write_topology_stage_status() {
  local stage="$1" state="$2"
  local target="${TOPO_STAGE_STATUS_FILE:-}"
  if [[ -z "$target" && -n "${CURRENT_SCALE_DIR:-}" ]]; then
    target="$CURRENT_SCALE_DIR/topology.stage"
  fi
  [[ -n "$target" ]] || return 0
  mkdir -p "$(dirname "$target")"
  cat >"$target" <<EOF
stage=$stage
state=$state
ts=$(date '+%F %T')
scale_dir=${CURRENT_SCALE_DIR:-}
EOF
}

topology_stage_begin() {
  local stage="$1"
  write_topology_stage_status "$stage" "running"
  log "topology stage begin: $stage"
}

topology_stage_done() {
  local stage="$1"
  write_topology_stage_status "$stage" "done"
  log "topology stage done: $stage"
}

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "需要 root 权限运行：sudo $0 ..." >&2
    exit 1
  fi
}

docker_t() {
  timeout "$DOCKER_TIMEOUT" docker "$@"
}

py_now_wall_ns() {
  python3 - <<'PY'
import time
print(time.time_ns())
PY
}

py_now_mono_ns() {
  python3 - <<'PY'
import time
print(time.clock_gettime_ns(time.CLOCK_MONOTONIC))
PY
}

check_image_present() {
  docker image inspect "$IMAGE" >/dev/null 2>&1
}

if [[ "${1:-}" == "--check" ]]; then
  require_root
  command -v docker >/dev/null 2>&1 || { echo "缺少 docker" >&2; exit 2; }
  command -v bpftrace >/dev/null 2>&1 || { echo "缺少 bpftrace" >&2; exit 2; }
  command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }
  [[ -f "$PARSER" ]] || { echo "缺少解析器: $PARSER" >&2; exit 2; }
  echo "docker: $(docker --version 2>/dev/null || true)"
  echo "bpftrace: $(bpftrace --version 2>/dev/null | head -n1 || true)"
  echo "python3: $(python3 --version 2>/dev/null || true)"
  echo "kernel: $(uname -r)"
  echo -n "image: "
  if check_image_present; then
    echo "OK ($IMAGE)"
  else
    echo "MISS ($IMAGE)"
  fi
  echo -n "kprobe:fib_table_insert "
  grep -qw "fib_table_insert" /proc/kallsyms 2>/dev/null && echo OK || echo MISS
  echo -n "tracepoint:syscalls:sys_enter_sendmsg "
  [[ -e /sys/kernel/debug/tracing/events/syscalls/sys_enter_sendmsg/id || -e /sys/kernel/tracing/events/syscalls/sys_enter_sendmsg/id ]] && echo OK || echo MISS
  echo -n "tracepoint:syscalls:sys_enter_sendmmsg "
  [[ -e /sys/kernel/debug/tracing/events/syscalls/sys_enter_sendmmsg/id || -e /sys/kernel/tracing/events/syscalls/sys_enter_sendmmsg/id ]] && echo OK || echo MISS
  exit 0
fi

require_root

validate_int() {
  local name="$1" val="$2"
  [[ "$val" =~ ^[0-9]+$ ]] || { echo "非法整数 $name=$val" >&2; exit 3; }
}

validate_float() {
  local name="$1" val="$2"
  [[ "$val" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "非法数值 $name=$val" >&2; exit 3; }
}

validate_int REPEATS "$REPEATS"
validate_int OBS_SIZE "$OBS_SIZE"
validate_int BG_SIZE "$BG_SIZE"
validate_int OBS_GRID_ROWS "$OBS_GRID_ROWS"
validate_int OBS_GRID_COLS "$OBS_GRID_COLS"
validate_int OBS_STATIC_ROUTES "$OBS_STATIC_ROUTES"
validate_int SETTLE_SEC "$SETTLE_SEC"
validate_int READY_TIMEOUT_SEC "$READY_TIMEOUT_SEC"
validate_int MEASURE_MAX_SEC "$MEASURE_MAX_SEC"
validate_int IDLE_MS "$IDLE_MS"
validate_int PRE_FAULT_SEC "$PRE_FAULT_SEC"
validate_int CREATE_JOBS "$CREATE_JOBS"
validate_int START_JOBS "$START_JOBS"
validate_int FRR_JOBS "$FRR_JOBS"
validate_int DOCKER_TIMEOUT "$DOCKER_TIMEOUT"
validate_int CLEANUP_WAIT_SEC "$CLEANUP_WAIT_SEC"
validate_float PING_INTERVAL "$PING_INTERVAL"
validate_float CLEANUP_POLL_SEC "$CLEANUP_POLL_SEC"

# Reserve four /8 blocks for redistributed static /24 routes so they never
# overlap with the loopback/link addressing used by the test topology.
OBS_STATIC_PREFIX_OCT1_MIN=20
OBS_STATIC_PREFIX_OCT1_MAX=23
OBS_STATIC_PREFIX_SPACE=$(( (OBS_STATIC_PREFIX_OCT1_MAX - OBS_STATIC_PREFIX_OCT1_MIN + 1) * 256 * 256 ))
TOTAL_OBS_STATIC_PREFIXES=$(( OBS_SIZE * OBS_STATIC_ROUTES ))

if (( TOTAL_OBS_STATIC_PREFIXES > OBS_STATIC_PREFIX_SPACE )); then
  echo "OBS_SIZE=${OBS_SIZE} 与 OBS_STATIC_ROUTES=${OBS_STATIC_ROUTES} 组合会生成 ${TOTAL_OBS_STATIC_PREFIXES} 条 static /24，超过当前前缀容量 ${OBS_STATIC_PREFIX_SPACE}。" >&2
  echo "请降低 OBS_STATIC_ROUTES/OBS_SIZE，或扩展 obs_static_prefix() 的编码空间。" >&2
  exit 3
fi

if (( OBS_SIZE < 5 )); then
  echo "OBS_SIZE 至少应为 5，以保证故障后仍有替代路径。" >&2
  exit 3
fi
if (( BG_SIZE < 1 )); then
  echo "BG_SIZE 至少应为 1。" >&2
  exit 3
fi
case "$OBS_TOPOLOGY" in
  ring|grid) ;;
  *) echo "OBS_TOPOLOGY 仅支持 ring|grid" >&2; exit 3 ;;
esac
if [[ "$OBS_TOPOLOGY" == "grid" ]]; then
  local_mid_row=$(( (OBS_GRID_ROWS + 1) / 2 ))
  if [[ -z "${OBS_PING_DST// }" ]]; then
    OBS_PING_DST=$(( (local_mid_row - 1) * OBS_GRID_COLS + OBS_GRID_COLS ))
  fi
  if [[ -z "${OBS_PING_SRC// }" ]]; then
    OBS_PING_SRC=$(( (local_mid_row - 1) * OBS_GRID_COLS + 1 ))
  fi
  if [[ -z "${OBS_FAULT_A// }" ]]; then
    OBS_FAULT_A=$(( (local_mid_row - 1) * OBS_GRID_COLS + (OBS_GRID_COLS / 2) ))
  fi
  if [[ -z "${OBS_FAULT_B// }" ]]; then
    OBS_FAULT_B=$(( OBS_FAULT_A + 1 ))
  fi
else
  if [[ -z "${OBS_PING_SRC// }" ]]; then
    OBS_PING_SRC=1
  fi
  if [[ -z "${OBS_FAULT_A// }" ]]; then
    OBS_FAULT_A=2
  fi
  if [[ -z "${OBS_FAULT_B// }" ]]; then
    OBS_FAULT_B=3
  fi
  if [[ -z "${OBS_PING_DST// }" ]]; then
    OBS_PING_DST=3
  fi
fi
validate_int OBS_PING_SRC "$OBS_PING_SRC"
validate_int OBS_PING_DST "$OBS_PING_DST"
validate_int OBS_FAULT_A "$OBS_FAULT_A"
validate_int OBS_FAULT_B "$OBS_FAULT_B"
if (( OBS_PING_SRC < 1 || OBS_PING_SRC > OBS_SIZE || OBS_PING_DST < 1 || OBS_PING_DST > OBS_SIZE )); then
  echo "OBS_PING_SRC/OBS_PING_DST 必须落在 1..OBS_SIZE" >&2
  exit 3
fi
if (( OBS_FAULT_A < 1 || OBS_FAULT_A > OBS_SIZE || OBS_FAULT_B < 1 || OBS_FAULT_B > OBS_SIZE )); then
  echo "OBS_FAULT_A/OBS_FAULT_B 必须落在 1..OBS_SIZE" >&2
  exit 3
fi
if [[ "$OBS_TOPOLOGY" == "grid" ]]; then
  if (( OBS_GRID_ROWS * OBS_GRID_COLS != OBS_SIZE )); then
    echo "grid 模式下要求 OBS_GRID_ROWS * OBS_GRID_COLS == OBS_SIZE" >&2
    exit 3
  fi
fi
if ! check_image_present; then
  echo "Docker 镜像不存在: $IMAGE" >&2
  echo "可先手动 docker pull 或调整 IMAGE。" >&2
  exit 2
fi

mkdir -p "$OUT_DIR" "$WORK_ROOT" /var/run/netns
if [[ ! -f "$SUMMARY_CSV" ]]; then
  echo "scale,repeat,obs_nodes,bg_nodes,convergence_ms,blackhole_ms,unique_prefixes_after_fault,unique_ns_prefixes_after_fault,unique_namespaces_after_fault,lag_pair_count,lag_p50_us,lag_p90_us,lag_p99_us,run_dir" >"$SUMMARY_CSV"
fi

loop_ip_for_obs() {
  local idx="$1"
  echo "10.250.0.${idx}"
}

loop_ip_for_bg() {
  local domain="$1" node="$2"
  local oct2=$((100 + (domain / 250)))
  local oct3=$((domain % 250))
  echo "10.${oct2}.${oct3}.${node}"
}

obs_static_prefix() {
  local node_idx="$1" route_idx="$2"
  local n=$(( (node_idx - 1) * OBS_STATIC_ROUTES + route_idx ))
  local oct1_span=$(( OBS_STATIC_PREFIX_OCT1_MAX - OBS_STATIC_PREFIX_OCT1_MIN + 1 ))
  local oct1_offset=$(( n / 65536 ))
  local rem=$(( n % 65536 ))
  local oct1 oct2 oct3
  if (( oct1_offset >= oct1_span )); then
    echo "obs_static_prefix overflow: n=${n} capacity=${OBS_STATIC_PREFIX_SPACE}" >&2
    return 1
  fi
  oct1=$(( OBS_STATIC_PREFIX_OCT1_MIN + oct1_offset ))
  oct2=$(( rem / 256 ))
  oct3=$(( rem % 256 ))
  printf '%d.%d.%d.0/24\n' "$oct1" "$oct2" "$oct3"
}

link_ips_for_seq() {
  local seq="$1"
  local base=$((seq * 4))
  local third=$((base / 256))
  local fourth=$((base % 256))
  printf '172.20.%d.%d/30 172.20.%d.%d/30\n' "$third" $((fourth + 1)) "$third" $((fourth + 2))
}

write_daemons() {
  local node="$1" path="$2"
  local obs_index="${OBS_NODE_IDX[$node]:-0}"
  local ospfd_flag="no"
  local staticd_flag="no"
  local ospfd_opts=""
  local staticd_opts=""
  if (( obs_index > 0 )); then
    ospfd_flag="yes"
    staticd_flag="yes"
    ospfd_opts='ospfd_options="  --daemon -A 127.0.0.1"'
    staticd_opts='staticd_options=" --daemon -A 127.0.0.1"'
  fi
  cat >"$path" <<EOF
# FRR daemons configuration
zebra=yes
bgpd=no
ospfd=$ospfd_flag
ospf6d=no
ripd=no
ripngd=no
isisd=no
pimd=no
ldpd=no
nhrpd=no
eigrpd=no
babeld=no
sharpd=no
staticd=$staticd_flag
pbrd=no
bfdd=no
fabricd=no
vtysh_enable=yes
zebra_options=" -s 90000000 --daemon -A 127.0.0.1"
bgpd_options="   --daemon -A 127.0.0.1"
$ospfd_opts
$staticd_opts
EOF
}

write_vtysh() {
  local path="$1"
  cat >"$path" <<'EOF'
service integrated-vtysh-config
EOF
}

write_frr_conf() {
  local node="$1" path="$2"
  local loop_ip="${NODE_LOOP[$node]}"
  local ifs_blob="${NODE_IFS[$node]:-}"
  local obs_index="${OBS_NODE_IDX[$node]:-0}"
  local route_count=0
  local ridx prefix
  if (( obs_index > 0 )); then
    route_count="$OBS_STATIC_ROUTES"
  fi
  {
    echo "frr version 9.1"
    echo "frr defaults traditional"
    echo "hostname $node"
    echo "! experiment default: keep FRR stdout quiet"
    echo "no ipv6 forwarding"
    echo "zebra dplane limit 10000"
    echo "service integrated-vtysh-config"
    if (( obs_index > 0 )); then
      echo "!"
      echo "ip router-id $loop_ip"
      echo "!"
      echo "interface lo"
      echo " ip address $loop_ip/32"
      echo " ip ospf area 0.0.0.0"
      echo "exit"
      while IFS= read -r dev; do
        [[ -z "${dev// }" ]] && continue
        echo "!"
        echo "interface $dev"
        echo " ip ospf area 0.0.0.0"
        echo " ip ospf network point-to-point"
        echo " ip ospf prefix-suppression"
        echo "exit"
      done <<<"$ifs_blob"
      if (( route_count > 0 )); then
        echo "!"
        echo "interface Null0"
        echo "exit"
        for ((ridx = 0; ridx < route_count; ridx++)); do
          prefix="$(obs_static_prefix "$obs_index" "$ridx")"
          echo "ip route $prefix Null0"
        done
      fi
      echo "!"
      echo "router ospf"
      echo " ospf router-id $loop_ip"
      echo " timers throttle spf 10 50 200"
      echo " maximum-paths 1"
      echo " passive-interface lo"
      if (( route_count > 0 )); then
        echo " redistribute static"
      fi
      echo "exit"
      echo "!"
    fi
  } >"$path"
}

append_iface() {
  local node="$1" dev="$2"
  NODE_IFS["$node"]+="${dev}"$'\n'
}

plan_link() {
  local node_a="$1" node_b="$2"
  local dev_a dev_b ip_a ip_b
  dev_a=$(printf 'l%05da' "$LINK_SEQ")
  dev_b=$(printf 'l%05db' "$LINK_SEQ")
  read -r ip_a ip_b < <(link_ips_for_seq "$LINK_SEQ")
  append_iface "$node_a" "$dev_a"
  append_iface "$node_b" "$dev_b"
  ALL_LINK_LINES+=("${node_a},${node_b},${dev_a},${dev_b},${ip_a},${ip_b}")

  if [[ "$node_a" == "${PREFIX}-o${OBS_FAULT_A}" && "$node_b" == "${PREFIX}-o${OBS_FAULT_B}" ]]; then
    FAULT_NODE_A="$node_a"
    FAULT_NODE_B="$node_b"
    FAULT_DEV_A="$dev_a"
    FAULT_DEV_B="$dev_b"
  fi
  LINK_SEQ=$((LINK_SEQ + 1))
}

reset_topology_state() {
  NODE_LOOP=()
  NODE_IFS=()
  NODE_PID=()
  OBS_NODE_IDX=()
  ALL_NODES=()
  OBS_NODES=()
  OBS_NS=()
  ALL_LINK_LINES=()
  FAULT_NODE_A=""
  FAULT_NODE_B=""
  FAULT_DEV_A=""
  FAULT_DEV_B=""
  FAULT_PID_A=""
  FAULT_PID_B=""
  LINK_SEQ=0
}

init_topology_plan() {
  local scale="$1"
  reset_topology_state

  local i d node name row col right down
  for ((i = 1; i <= OBS_SIZE; i++)); do
    name="${PREFIX}-o${i}"
    ALL_NODES+=("$name")
    OBS_NODES+=("$name")
    NODE_LOOP["$name"]="$(loop_ip_for_obs "$i")"
    OBS_NODE_IDX["$name"]="$i"
  done

  if [[ "$OBS_TOPOLOGY" == "ring" ]]; then
    for ((i = 1; i < OBS_SIZE; i++)); do
      plan_link "${PREFIX}-o${i}" "${PREFIX}-o$((i + 1))"
    done
    plan_link "${PREFIX}-o${OBS_SIZE}" "${PREFIX}-o1"
  else
    for ((row = 1; row <= OBS_GRID_ROWS; row++)); do
      for ((col = 1; col <= OBS_GRID_COLS; col++)); do
        i=$(( (row - 1) * OBS_GRID_COLS + col ))
        if (( col < OBS_GRID_COLS )); then
          right=$(( i + 1 ))
          plan_link "${PREFIX}-o${i}" "${PREFIX}-o${right}"
        fi
        if (( row < OBS_GRID_ROWS )); then
          down=$(( i + OBS_GRID_COLS ))
          plan_link "${PREFIX}-o${i}" "${PREFIX}-o${down}"
        fi
      done
    done
  fi
  [[ -n "${FAULT_NODE_A// }" && -n "${FAULT_NODE_B// }" ]] || {
    echo "未找到观测域故障链路 ${OBS_FAULT_A}-${OBS_FAULT_B}，请检查拓扑与参数" >&2
    exit 4
  }

  for ((d = 1; d <= scale; d++)); do
    name=$(printf '%s-b%04d' "$PREFIX" "$d")
    ALL_NODES+=("$name")
    NODE_LOOP["$name"]="$(loop_ip_for_bg "$d" 1)"
  done
}

write_node_configs() {
  local node node_dir frr_dir
  mkdir -p "$CURRENT_CONFIG_DIR"
  for node in "${ALL_NODES[@]}"; do
    node_dir="$CURRENT_CONFIG_DIR/$node"
    frr_dir="$node_dir/frr"
    mkdir -p "$frr_dir"
    write_daemons "$node" "$frr_dir/daemons"
    write_vtysh "$frr_dir/vtysh.conf"
    write_frr_conf "$node" "$frr_dir/frr.conf"
  done
}

cleanup_topology() {
  local -a cids=()
  local -a pids=()
  local pid
  local deadline remain

  mapfile -t cids < <(docker ps -aq --filter "label=${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || true)
  if (( ${#cids[@]} > 0 )); then
    while read -r pid; do
      [[ -n "${pid// }" && "$pid" != "0" ]] && pids+=("$pid")
    done < <(docker inspect --format '{{.State.Pid}}' "${cids[@]}" 2>/dev/null || true)
    docker rm -f "${cids[@]}" >/dev/null 2>&1 || true

    deadline=$((SECONDS + CLEANUP_WAIT_SEC))
    while true; do
      mapfile -t cids < <(docker ps -aq --filter "label=${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || true)
      if (( ${#cids[@]} == 0 )); then
        break
      fi
      if (( SECONDS >= deadline )); then
        echo "等待容器删除完成超时，剩余 ${#cids[@]} 个容器" >&2
        printf '%s\n' "${cids[@]}" >&2
        exit 4
      fi
      remain=$((deadline - SECONDS))
      log "Waiting for cleanup to finish (${#cids[@]} containers remaining, ${remain}s left)"
      sleep "$CLEANUP_POLL_SEC"
    done
  fi

  for pid in "${pids[@]}"; do
    rm -f "/var/run/netns/$pid" >/dev/null 2>&1 || true
  done

  CURRENT_PING_PID=""
}

on_exit() {
  if [[ -n "${CURRENT_PING_PID:-}" ]]; then
    kill -INT "$CURRENT_PING_PID" >/dev/null 2>&1 || true
    wait "$CURRENT_PING_PID" 2>/dev/null || true
  fi
  if [[ "$KEEP_TOPOLOGY" != "1" ]]; then
    cleanup_topology || true
  fi
  sem_close || true
}

trap on_exit EXIT

create_container_one() {
  local node="$1"
  local node_dir="$CURRENT_CONFIG_DIR/$node/frr"
  docker_t create \
    --log-driver=none \
    --privileged \
    --network none \
    --name "$node" \
    --label "${LABEL_KEY}=${LABEL_VAL}" \
    -v "$node_dir:/etc/frr" \
    --entrypoint /bin/sh \
    "$IMAGE" \
    -c "while :; do sleep 2073600; done" >/dev/null
}

start_container_one() {
  local node="$1"
  docker_t start "$node" >/dev/null
}

create_and_start_containers() {
  local node fail_file
  fail_file="$CURRENT_RUN_DIR/container_create.fail"
  rm -f "$fail_file"

  log "Creating ${#ALL_NODES[@]} containers"
  sem_init "$CREATE_JOBS"
  for node in "${ALL_NODES[@]}"; do
    sem_acquire
    {
      create_container_one "$node" || : >"$fail_file"
      sem_release
    } &
  done
  wait
  sem_close
  [[ ! -f "$fail_file" ]] || { echo "容器创建阶段存在失败" >&2; exit 4; }

  log "Starting ${#ALL_NODES[@]} containers"
  fail_file="$CURRENT_RUN_DIR/container_start.fail"
  rm -f "$fail_file"
  sem_init "$START_JOBS"
  for node in "${ALL_NODES[@]}"; do
    sem_acquire
    {
      start_container_one "$node" || : >"$fail_file"
      sem_release
    } &
  done
  wait
  sem_close
  [[ ! -f "$fail_file" ]] || { echo "容器启动阶段存在失败" >&2; exit 4; }
}

map_pids() {
  local node pid
  for node in "${ALL_NODES[@]}"; do
    pid="$(docker inspect -f '{{.State.Pid}}' "$node" 2>/dev/null || true)"
    [[ -n "${pid// }" && "$pid" != "0" ]] || { echo "无法获取 PID: $node" >&2; exit 4; }
    NODE_PID["$node"]="$pid"
    ln -sf "/proc/$pid/ns/net" "/var/run/netns/$pid"
  done
  FAULT_PID_A="${NODE_PID[$FAULT_NODE_A]}"
  FAULT_PID_B="${NODE_PID[$FAULT_NODE_B]}"
}

configure_lo() {
  local node pid loop obs_index
  for node in "${ALL_NODES[@]}"; do
    pid="${NODE_PID[$node]}"
    loop="${NODE_LOOP[$node]}"
    obs_index="${OBS_NODE_IDX[$node]:-0}"
    if (( obs_index > 0 )); then
      nsenter -t "$pid" -n sh -c "
        sysctl -w net.ipv4.ip_forward=1 >/dev/null
        sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
        sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
        ip link set lo up
        ip addr add ${loop}/32 dev lo 2>/dev/null || true
      " >/dev/null
    else
      nsenter -t "$pid" -n ip link set lo up >/dev/null
    fi
  done
}

build_links() {
  local line node_a node_b dev_a dev_b ip_a ip_b pid_a pid_b
  log "Creating ${#ALL_LINK_LINES[@]} veth links"
  for line in "${ALL_LINK_LINES[@]}"; do
    IFS=',' read -r node_a node_b dev_a dev_b ip_a ip_b <<<"$line"
    pid_a="${NODE_PID[$node_a]}"
    pid_b="${NODE_PID[$node_b]}"

    ip link add "$dev_a" type veth peer name "$dev_b" >/dev/null 2>&1 || {
      echo "创建链路失败: $node_a/$node_b ($dev_a,$dev_b)" >&2
      exit 4
    }
    ip link set "$dev_a" netns "$pid_a"
    ip link set "$dev_b" netns "$pid_b"

    nsenter -t "$pid_a" -n sh -c "
      ip addr add $ip_a dev $dev_a
      ip link set $dev_a up
    " >/dev/null
    nsenter -t "$pid_b" -n sh -c "
      ip addr add $ip_b dev $dev_b
      ip link set $dev_b up
    " >/dev/null
  done
}

start_frr_one() {
  local node="$1"
  local log_dir="$CURRENT_RUN_DIR/frr_start_logs"
  local log_file="$log_dir/${node}.log"
  mkdir -p "$log_dir"
  : >"$log_file"
  if start_frr_attempt "$node" "$log_file" "attempt_1"; then
    return 0
  fi
  sleep 0.2
  start_frr_attempt "$node" "$log_file" "attempt_2"
}

frr_start_status_ok() {
  local node="$1"
  docker_t exec "$node" sh -lc '
status="$(/usr/lib/frr/frrinit.sh status 2>/dev/null || true)"
printf "%s\n" "$status"
printf "%s\n" "$status" | grep -Fq "Status of watchfrr: running" || exit 1
printf "%s\n" "$status" | grep -Fq "Status of zebra: running" || exit 1
printf "%s\n" "$status" | grep -Fq "Status of mgmtd: running" || exit 1
printf "%s\n" "$status" | grep -Fq "Status of staticd: running" || exit 1
if grep -Eq "^[[:space:]]*ospfd=yes" /etc/frr/daemons 2>/dev/null; then
  printf "%s\n" "$status" | grep -Fq "Status of ospfd: running" || exit 1
fi
'
}

start_frr_attempt() {
  local node="$1" log_file="$2" attempt_label="$3"
  {
    printf '=== %s ===\n' "$attempt_label"
    docker_t exec "$node" sh -lc 'rm -f /var/run/frr/*.pid /var/run/frr/*.vty /var/run/frr/zserv.api; /usr/lib/frr/frrinit.sh start'
    printf '%s\n' '--- status ---'
    frr_start_status_ok "$node"
  } >>"$log_file" 2>&1
}

start_frr_all() {
  local node fail_file
  log "Starting FRR on ${#ALL_NODES[@]} nodes"
  fail_file="$CURRENT_RUN_DIR/frr_start.fail"
  rm -f "$fail_file"
  sem_init "$FRR_JOBS"
  for node in "${ALL_NODES[@]}"; do
    sem_acquire
    {
      start_frr_one "$node" || printf '%s\n' "$node" >>"$fail_file"
      sem_release
    } &
  done
  wait
  sem_close
  [[ ! -f "$fail_file" ]] || { echo "FRR 启动阶段存在失败，详见 $CURRENT_RUN_DIR/frr_start_logs/*.log" >&2; cat "$fail_file" >&2; exit 4; }
}

wait_observation_ready() {
  local src="${PREFIX}-o${OBS_PING_SRC}"
  local dst="${NODE_LOOP[${PREFIX}-o${OBS_PING_DST}]}"
  local src_ip="${NODE_LOOP[$src]}"
  local pid="${NODE_PID[$src]}"
  local deadline=$((SECONDS + READY_TIMEOUT_SEC))
  local ok=0

  log "Waiting for observation domain to converge before measurement"
  while (( SECONDS < deadline )); do
    if nsenter -t "$pid" -n ping -n -I "$src_ip" -c 1 -W 1 "$dst" >/dev/null 2>&1; then
      ok=1
      break
    fi
    sleep 1
  done

  if (( ok == 0 )); then
    echo "观测域未在 ${READY_TIMEOUT_SEC}s 内完成初始收敛" >&2
    exit 5
  fi

  sleep "$SETTLE_SEC"
}

start_ping() {
  local src="${PREFIX}-o${OBS_PING_SRC}"
  local dst="${NODE_LOOP[${PREFIX}-o${OBS_PING_DST}]}"
  local src_ip="${NODE_LOOP[$src]}"
  local pid="${NODE_PID[$src]}"
  CURRENT_PING_PID=""
  : >"$CURRENT_PING_RAW"
  nsenter -t "$pid" -n ping -n -I "$src_ip" -O -D -i "$PING_INTERVAL" -W 1 "$dst" >"$CURRENT_PING_RAW" 2>&1 &
  CURRENT_PING_PID=$!
}

stop_ping() {
  if [[ -n "${CURRENT_PING_PID:-}" ]]; then
    kill -INT "$CURRENT_PING_PID" >/dev/null 2>&1 || true
    wait "$CURRENT_PING_PID" 2>/dev/null || true
    CURRENT_PING_PID=""
  fi
}

build_ns_condition() {
  local cond="" ns
  for ns in "${OBS_NS[@]}"; do
    if [[ -z "$cond" ]]; then
      cond="\$ns == $ns"
    else
      cond="$cond || \$ns == $ns"
    fi
  done
  [[ -n "$cond" ]] || { echo "无法构造观测域 netns 条件" >&2; exit 4; }
  printf '%s' "$cond"
}

write_measure_program() {
  local ns_cond
  ns_cond="$(build_ns_condition)"
  cat >"$CURRENT_BT_PROGRAM" <<BT
#!/usr/bin/env bpftrace

BEGIN
{
  @last = 0;
  @fib_cnt = 0;
  printf("READY\\n");
}

tracepoint:syscalls:sys_exit_sendmsg
/ (comm == "zebra" || comm == "zebra_dplane") /
{
  \$ns = curtask->nsproxy->net_ns->ns.inum;
  if (!(${ns_cond})) { return; }
  if ((int64)args->ret < 0) { return; }
  printf("CTRL,%llu,%llu,%s,sendmsg,%lld\\n", (uint64)nsecs, (uint64)\$ns, comm, (int64)1);
}

tracepoint:syscalls:sys_exit_sendmmsg
/ (comm == "zebra" || comm == "zebra_dplane") /
{
  \$ns = curtask->nsproxy->net_ns->ns.inum;
  if (!(${ns_cond})) { return; }
  if ((int64)args->ret <= 0) { return; }
  printf("CTRL,%llu,%llu,%s,sendmmsg,%lld\\n", (uint64)nsecs, (uint64)\$ns, comm, (int64)args->ret);
}

kprobe:fib_table_insert
{
  \$ns = curtask->nsproxy->net_ns->ns.inum;
  if (!(${ns_cond})) { return; }

  \$cfg = (struct fib_config *)arg2;
  \$proto = \$cfg->fc_protocol;
  if (\$proto != 11 && \$proto != 188) { return; }

  \$ts = (uint64)nsecs;
  if (\$ts > (uint64)@last) { @last = \$ts; }
  @fib_cnt = @fib_cnt + 1;
  printf("FIB,%llu,%llu,%u,%u,%u\\n", \$ts, (uint64)\$ns, (uint32)\$proto, (uint32)\$cfg->fc_dst, (uint32)\$cfg->fc_dst_len);
}

interval:s:1
{
  if (@fib_cnt > 0) {
    \$idle_ms = (uint64)(((uint64)nsecs - (uint64)@last) / 1000000);
    if (\$idle_ms > (uint64)${IDLE_MS}) { exit(); }
  }
}

interval:s:${MEASURE_MAX_SEC}
{
  exit();
}

END
{
  printf("FINAL,%llu,%llu\\n", (uint64)@fib_cnt, (uint64)@last);
}
BT
}

inject_fault() {
  nsenter -t "$FAULT_PID_A" -n ip link set "$FAULT_DEV_A" down >/dev/null
  nsenter -t "$FAULT_PID_B" -n ip link set "$FAULT_DEV_B" down >/dev/null
}

restore_fault() {
  nsenter -t "$FAULT_PID_A" -n ip link set "$FAULT_DEV_A" up >/dev/null
  nsenter -t "$FAULT_PID_B" -n ip link set "$FAULT_DEV_B" up >/dev/null
}

run_bpftrace_and_fault() {
  local fault_wall_ns="" fault_mono_ns="" line bt_pid
  CURRENT_READY=0
  : >"$CURRENT_BT_RAW"
  : >"$CURRENT_BT_ERR"

  coproc BT_PROC { exec bpftrace -q "$CURRENT_BT_PROGRAM" 2>>"$CURRENT_BT_ERR"; }
  bt_pid="${BT_PROC_PID:-0}"
  if [[ "$bt_pid" == "0" ]]; then
    echo "无法启动 bpftrace" >&2
    exit 6
  fi

  while IFS= read -r line <&"${BT_PROC[0]}"; do
    printf '%s\n' "$line" >>"$CURRENT_BT_RAW"
    if [[ "$CURRENT_READY" == "0" && "$line" == "READY" ]]; then
      CURRENT_READY=1
      sleep "$PRE_FAULT_SEC"
      fault_wall_ns="$(py_now_wall_ns)"
      fault_mono_ns="$(py_now_mono_ns)"
      inject_fault
    fi
  done

  wait "$bt_pid" 2>/dev/null || true

  if [[ "$CURRENT_READY" != "1" ]]; then
    echo "bpftrace 未进入 READY 状态，请检查 $CURRENT_BT_ERR" >&2
    exit 6
  fi
  [[ -n "$fault_wall_ns" && -n "$fault_mono_ns" ]] || {
    echo "故障时间戳采集失败" >&2
    exit 6
  }

  printf '%s %s\n' "$fault_wall_ns" "$fault_mono_ns"
}

collect_observation_ns() {
  local node pid nslink inum
  OBS_NS=()
  for node in "${OBS_NODES[@]}"; do
    pid="${NODE_PID[$node]}"
    nslink="$(readlink "/proc/$pid/ns/net" 2>/dev/null || true)"
    inum="${nslink#net:[}"
    inum="${inum%]}"
    [[ "$inum" =~ ^[0-9]+$ ]] || { echo "读取 netns inode 失败: $node" >&2; exit 4; }
    OBS_NS+=("$inum")
  done
}

metric_from_summary() {
  local file="$1" key="$2"
  awk -F, -v key="$key" '$1 == key { gsub(/\r/, "", $2); print $2; exit }' "$file"
}

write_meta_env() {
  local file="$1" scale="$2" repeat="$3" fault_wall_ns="$4" fault_mono_ns="$5"
  cat >"$file" <<EOF
scale=$scale
repeat=$repeat
obs_size=$OBS_SIZE
obs_topology=$OBS_TOPOLOGY
obs_grid_rows=$OBS_GRID_ROWS
obs_grid_cols=$OBS_GRID_COLS
obs_ping_src=$OBS_PING_SRC
obs_ping_dst=$OBS_PING_DST
obs_fault_a=$OBS_FAULT_A
obs_fault_b=$OBS_FAULT_B
obs_static_routes=$OBS_STATIC_ROUTES
bg_nodes=$scale
ping_interval=$PING_INTERVAL
idle_ms=$IDLE_MS
measure_max_sec=$MEASURE_MAX_SEC
settle_sec=$SETTLE_SEC
pre_fault_sec=$PRE_FAULT_SEC
fault_node_a=$FAULT_NODE_A
fault_node_b=$FAULT_NODE_B
fault_dev_a=$FAULT_DEV_A
fault_dev_b=$FAULT_DEV_B
fault_wall_ns=$fault_wall_ns
fault_mono_ns=$fault_mono_ns
run_dir=$CURRENT_RUN_DIR
image=$IMAGE
EOF
}

write_build_only_meta_env() {
  local file="$1" scale="$2"
  cat >"$file" <<EOF
scale=$scale
repeat=0
obs_size=$OBS_SIZE
obs_topology=$OBS_TOPOLOGY
obs_grid_rows=$OBS_GRID_ROWS
obs_grid_cols=$OBS_GRID_COLS
obs_ping_src=$OBS_PING_SRC
obs_ping_dst=$OBS_PING_DST
obs_fault_a=$OBS_FAULT_A
obs_fault_b=$OBS_FAULT_B
obs_static_routes=$OBS_STATIC_ROUTES
bg_nodes=$scale
ping_interval=$PING_INTERVAL
idle_ms=$IDLE_MS
measure_max_sec=$MEASURE_MAX_SEC
settle_sec=$SETTLE_SEC
pre_fault_sec=$PRE_FAULT_SEC
fault_node_a=$FAULT_NODE_A
fault_node_b=$FAULT_NODE_B
fault_dev_a=$FAULT_DEV_A
fault_dev_b=$FAULT_DEV_B
fault_wall_ns=0
fault_mono_ns=0
run_dir=$CURRENT_SCALE_DIR
image=$IMAGE
EOF
}

append_global_summary() {
  local scale="$1" repeat="$2" run_dir="$3"
  local summary_file="$run_dir/summary.csv"
  local convergence_ms blackhole_ms lag_pair_count lag_p50_us lag_p90_us lag_p99_us
  local unique_prefixes unique_ns_prefixes unique_ns_count
  convergence_ms="$(metric_from_summary "$summary_file" convergence_ms)"
  blackhole_ms="$(metric_from_summary "$summary_file" blackhole_ms)"
  lag_pair_count="$(metric_from_summary "$summary_file" lag_pair_count)"
  unique_prefixes="$(metric_from_summary "$summary_file" unique_prefixes_after_fault)"
  unique_ns_prefixes="$(metric_from_summary "$summary_file" unique_ns_prefixes_after_fault)"
  unique_ns_count="$(metric_from_summary "$summary_file" unique_namespaces_after_fault)"
  lag_p50_us="$(metric_from_summary "$summary_file" lag_p50_us)"
  lag_p90_us="$(metric_from_summary "$summary_file" lag_p90_us)"
  lag_p99_us="$(metric_from_summary "$summary_file" lag_p99_us)"
  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$scale" "$repeat" "$OBS_SIZE" "$scale" \
    "$convergence_ms" "$blackhole_ms" "$unique_prefixes" "$unique_ns_prefixes" "$unique_ns_count" "$lag_pair_count" \
    "$lag_p50_us" "$lag_p90_us" "$lag_p99_us" "$run_dir" >>"$SUMMARY_CSV"
}

setup_scale_topology() {
  local scale="$1"
  CURRENT_SCALE_DIR="$OUT_DIR/scale_$(printf '%04d' "$scale")"
  CURRENT_RUN_DIR="$CURRENT_SCALE_DIR"
  CURRENT_CONFIG_DIR="$CURRENT_SCALE_DIR/config"
  mkdir -p "$CURRENT_SCALE_DIR"

  topology_stage_begin cleanup
  cleanup_topology
  topology_stage_done cleanup
  topology_stage_begin plan
  init_topology_plan "$scale"
  topology_stage_done plan
  topology_stage_begin write_configs
  write_node_configs
  topology_stage_done write_configs
  topology_stage_begin containers
  create_and_start_containers
  topology_stage_done containers
  topology_stage_begin map_pids
  map_pids
  topology_stage_done map_pids
  topology_stage_begin configure_lo
  configure_lo
  topology_stage_done configure_lo
  topology_stage_begin build_links
  build_links
  topology_stage_done build_links
  topology_stage_begin start_frr
  start_frr_all
  topology_stage_done start_frr
  topology_stage_begin collect_observation_ns
  collect_observation_ns
  topology_stage_done collect_observation_ns
}

run_single_experiment() {
  local scale="$1" repeat="$2"
  local fault_wall_ns fault_mono_ns

  CURRENT_SCALE_DIR="$OUT_DIR/scale_$(printf '%04d' "$scale")"
  CURRENT_RUN_DIR="$CURRENT_SCALE_DIR/run_$(printf '%03d' "$repeat")"
  CURRENT_BT_RAW="$CURRENT_RUN_DIR/bpftrace.raw"
  CURRENT_BT_ERR="$CURRENT_RUN_DIR/bpftrace.err"
  CURRENT_PING_RAW="$CURRENT_RUN_DIR/ping.raw"
  CURRENT_BT_PROGRAM="$CURRENT_RUN_DIR/measure.bt"
  mkdir -p "$CURRENT_RUN_DIR"

  log "==== scale=$scale repeat=$repeat ===="
  if (( repeat > 1 )); then
    restore_fault
  fi
  wait_observation_ready
  write_measure_program
  start_ping
  read -r fault_wall_ns fault_mono_ns < <(run_bpftrace_and_fault)
  stop_ping

  write_meta_env "$CURRENT_RUN_DIR/meta.env" "$scale" "$repeat" "$fault_wall_ns" "$fault_mono_ns"

  python3 "$PARSER" \
    --bt-raw "$CURRENT_BT_RAW" \
    --ping-raw "$CURRENT_PING_RAW" \
    --out-dir "$CURRENT_RUN_DIR" \
    --fault-mono-ns "$fault_mono_ns" \
    --fault-wall-ns "$fault_wall_ns" \
    --ping-interval-ms "$(python3 - <<PY
print(float("$PING_INTERVAL") * 1000.0)
PY
)"

  append_global_summary "$scale" "$repeat" "$CURRENT_RUN_DIR"
}

main() {
  local scale repeat
  local -a scale_list=()
  IFS=',' read -r -a scale_list <<<"$SCALES"
  for scale in "${scale_list[@]}"; do
    scale="${scale// /}"
    [[ -n "$scale" ]] || continue
    validate_int SCALE "$scale"
    setup_scale_topology "$scale"
    if [[ "$BUILD_ONLY" == "1" ]]; then
      write_build_only_meta_env "$CURRENT_SCALE_DIR/meta.env" "$scale"
      log "Build-only mode done for scale=$scale: $CURRENT_SCALE_DIR"
      continue
    fi
    for ((repeat = 1; repeat <= REPEATS; repeat++)); do
      run_single_experiment "$scale" "$repeat"
    done
    if [[ "$KEEP_TOPOLOGY" != "1" ]]; then
      cleanup_topology
    fi
  done
  log "All done. Summary: $SUMMARY_CSV"
}

main "$@"
