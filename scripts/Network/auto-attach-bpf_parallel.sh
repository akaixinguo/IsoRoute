#!/bin/bash
# attach-bpf-auto.sh - 自动发现带有 fpm=enabled 标签的容器并挂载 eBPF (并行版)

set -e

# ==================== 配置区域 ====================
BPF_PROG_PATH="${BPF_PROG_PATH:-/sys/fs/bpf/fpm_agent/prog}"
TARGET_LABEL="${TARGET_LABEL:-fpm=enabled}"
MAX_PARALLEL=${MAX_PARALLEL:-16}
# Guard against a single hung nsenter/tc/docker call blocking the whole
# `wait -n` fanout indefinitely (observed at 1584-node scale: the parent
# stayed in do_wait with no live children under it).
DOCKER_INSPECT_TIMEOUT_SEC=${DOCKER_INSPECT_TIMEOUT_SEC:-15}
NSENTER_TIMEOUT_SEC=${NSENTER_TIMEOUT_SEC:-10}

# 颜色
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

# 临时目录
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

# ==================== 辅助函数 ====================

require_root() {
    if [ "$EUID" -ne 0 ]; then
        echo -e "${RED}Error: This script must be run as root (sudo).${NC}"
        exit 1
    fi
}

get_container_pid() {
    docker inspect -f '{{.State.Pid}}' "$1" 2>/dev/null
}

exec_ns() {
    local pid=$1; shift
    nsenter -t "$pid" -n "$@"
}

list_ifaces() {
    local pid=$1
    exec_ns "$pid" ip -o link show 2>/dev/null \
        | awk -F': ' '{print $2}' \
        | cut -d@ -f1 \
        | grep -v '^lo$'
}

# 判断接口类型并返回: skip, egress, ingress
get_iface_action() {
    local iface=$1
    case "$iface" in
        lo)           echo "none" ;;
        eth0)         echo "skip" ;;
        dummy*|fwd*)  echo "egress" ;;
        vS*_S*)       echo "ingress" ;;
        *)            echo "default-ingress" ;;
    esac
}

# 执行单个任务
execute_task() {
    local pid=$1
    local iface=$2
    local action=$3
    local outfile=$4

    case "$action" in
        skip)
            echo -e "    ${YELLOW}[skip]${NC}    $iface (management)" > "$outfile"
            ;;
        egress)
            exec_ns "$pid" tc qdisc add dev "$iface" clsact 2>/dev/null || true
            exec_ns "$pid" tc filter del dev "$iface" egress 2>/dev/null || true
            exec_ns "$pid" tc filter add dev "$iface" egress bpf da \
                object-pinned "$BPF_PROG_PATH" 2>/dev/null || true
            echo -e "    ${GREEN}[egress]${NC}  $iface" > "$outfile"
            ;;
        ingress|default-ingress)
            exec_ns "$pid" tc qdisc add dev "$iface" clsact 2>/dev/null || true
            exec_ns "$pid" tc filter del dev "$iface" ingress 2>/dev/null || true
            exec_ns "$pid" tc filter add dev "$iface" ingress bpf da \
                object-pinned "$BPF_PROG_PATH" 2>/dev/null || true
            if [ "$action" = "default-ingress" ]; then
                echo -e "    ${YELLOW}[default-ingress]${NC} $iface" > "$outfile"
            else
                echo -e "    ${GREEN}[ingress]${NC} $iface" > "$outfile"
            fi
            ;;
    esac
}

# ==================== 主逻辑 ====================

require_root

if [ ! -e "$BPF_PROG_PATH" ]; then
    echo -e "${RED}Error: BPF program not found at $BPF_PROG_PATH${NC}"
    echo "Please run setup-bpf.sh first to load and pin the program."
    exit 1
fi

echo -e "Searching for containers with label: ${GREEN}$TARGET_LABEL${NC} ..."

mapfile -t TARGET_CONTAINERS < <(docker ps -f "label=$TARGET_LABEL" --format "{{.Names}}" | sort)

count=${#TARGET_CONTAINERS[@]}

if [ "$count" -eq 0 ]; then
    echo -e "${YELLOW}No containers found with label '$TARGET_LABEL'.${NC}"
    exit 0
fi

echo -e "Found ${GREEN}$count${NC} containers."
echo ""

# ==================== 阶段1: 收集所有任务 ====================

echo -e "${BLUE}[Phase 1]${NC} Collecting containers and interfaces..."

declare -a TASKS=()         # 格式: "container_idx:iface_idx:pid:iface:action"
declare -A CONTAINER_PIDS   # container -> pid
declare -A CONTAINER_IFACES # container -> "iface1 iface2 ..."

container_idx=0
total_ifaces=0

for container in "${TARGET_CONTAINERS[@]}"; do
    pid=$(get_container_pid "$container")
    
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        echo -e "  ${YELLOW}Warning: Cannot get PID for $container, skipping${NC}"
        continue
    fi
    
    CONTAINER_PIDS["$container"]=$pid
    
    ifaces=$(list_ifaces "$pid")
    CONTAINER_IFACES["$container"]=$ifaces
    
    iface_idx=0
    iface_count=0
    for iface in $ifaces; do
        action=$(get_iface_action "$iface")
        if [ "$action" != "none" ]; then
            TASKS+=("${container_idx}:${iface_idx}:${pid}:${iface}:${action}")
            iface_idx=$((iface_idx + 1))
            iface_count=$((iface_count + 1))
        fi
    done
    
    total_ifaces=$((total_ifaces + iface_count))
    echo -e "  ${GREEN}$container${NC}: $iface_count interfaces"
    
    container_idx=$((container_idx + 1))
done

echo ""
echo -e "Total: ${GREEN}${#TARGET_CONTAINERS[@]}${NC} containers, ${GREEN}$total_ifaces${NC} interfaces"
echo ""

# ==================== 阶段2: 并行执行所有任务 ====================

echo -e "${BLUE}[Phase 2]${NC} Attaching BPF programs (parallelism: $MAX_PARALLEL)..."

start_time=$(date +%s)

running=0
task_num=0

for task in "${TASKS[@]}"; do
    IFS=':' read -r c_idx i_idx pid iface action <<< "$task"
    
    # 控制并行数
    while [ "$running" -ge "$MAX_PARALLEL" ]; do
        wait -n 2>/dev/null || sleep 0.01
        running=$((running - 1))
    done
    
    # 输出文件: 按 container_idx 和 iface_idx 命名保证顺序
    outfile=$(printf "%s/%03d_%03d.out" "$TEMP_DIR" "$c_idx" "$i_idx")
    
    execute_task "$pid" "$iface" "$action" "$outfile" &
    running=$((running + 1))
    task_num=$((task_num + 1))
done

# 等待所有任务完成
wait

end_time=$(date +%s)
duration=$((end_time - start_time))

echo -e "  Completed $task_num tasks in ${duration}s"
echo ""

# ==================== 阶段3: 按顺序输出结果 ====================

echo -e "${BLUE}[Phase 3]${NC} Results:"
echo ""

current_container_idx=-1

for outfile in $(ls "$TEMP_DIR"/*.out 2>/dev/null | sort); do
    # 从文件名提取 container_idx
    filename=$(basename "$outfile")
    c_idx=${filename%%_*}
    c_idx=$((10#$c_idx))  # 去掉前导零
    
    # 如果是新容器，打印容器头
    if [ "$c_idx" -ne "$current_container_idx" ]; then
        if [ "$current_container_idx" -ne -1 ]; then
            echo ""
        fi
        container="${TARGET_CONTAINERS[$c_idx]}"
        echo -e "${BLUE}=== Container: $container ===${NC}"
        current_container_idx=$c_idx
    fi
    
    cat "$outfile"
done

echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}All Done! Processed $count containers, $total_ifaces interfaces in ${duration}s${NC}"
