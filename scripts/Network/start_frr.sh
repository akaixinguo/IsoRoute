#!/bin/bash
# start-frr.sh - 并行启动容器内的 FRR 服务

set -e

# ==================== 配置区域 ====================
# 默认匹配前缀，可根据需要修改，例如 "^frr" 或 "^S"
CONTAINER_PREFIX=${CONTAINER_PREFIX:-"^S"}
# 最大并行数
MAX_PARALLEL=${MAX_PARALLEL:-8}

# 颜色定义
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

# 临时目录 (用于存放并行任务的输出)
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

# ==================== 辅助函数 ====================

require_root() {
    if [ "$EUID" -ne 0 ]; then
        echo -e "${RED}Error: This script must be run as root (sudo).${NC}"
        exit 1
    fi
}

# 核心功能：启动单个容器的 FRR
start_frr() {
    local container=$1
    local outfile=$2
    
    # 使用用户指定的命令启动 FRR
    # 注意：这里会捕获 exit code 来判断成功与否
    if docker exec "$container" /usr/lib/frr/frrinit.sh start > /dev/null 2>&1; then
        echo -e "  ${GREEN}[OK]${NC}   $container" > "$outfile"
    else
        # 由于命令重定向了 stderr，这里只能报告失败，无法打印具体错误日志
        echo -e "  ${RED}[FAIL]${NC} $container (Exit Code: $?)" > "$outfile"
    fi
}

# ==================== 主逻辑 ====================

# 检查权限
require_root

echo -e "Searching for containers matching: ${GREEN}$CONTAINER_PREFIX${NC} ..."

# 获取目标容器列表
mapfile -t TARGET_CONTAINERS < <(docker ps --format '{{.Names}}' | grep "$CONTAINER_PREFIX" | sort)

count=${#TARGET_CONTAINERS[@]}

if [ "$count" -eq 0 ]; then
    echo -e "${YELLOW}No containers found matching '$CONTAINER_PREFIX'.${NC}"
    exit 0
fi

# ==================== 阶段1: 显示目标容器 ====================

echo -e "Found ${GREEN}$count${NC} containers:"
for container in "${TARGET_CONTAINERS[@]}"; do
    echo -e "  - $container"
done
echo ""

# ==================== 阶段2: 并行执行 ====================

echo -e "${BLUE}[Starting]${NC} Starting FRR service (parallelism: $MAX_PARALLEL)..."
echo ""

start_time=$(date +%s)

running=0

for i in "${!TARGET_CONTAINERS[@]}"; do
    container="${TARGET_CONTAINERS[$i]}"
    # 为每个任务创建一个独立的临时输出文件
    outfile=$(printf "%s/%03d_%s.out" "$TEMP_DIR" "$i" "$container")
    
    # 控制并行数 (Semaphore pattern)
    while [ "$running" -ge "$MAX_PARALLEL" ]; do
        # 等待任意一个后台任务结束
        wait -n 2>/dev/null || sleep 0.01
        running=$((running - 1))
    done
    
    # 后台执行任务
    start_frr "$container" "$outfile" &
    running=$((running + 1))
done

# 等待剩余的所有任务完成
wait

end_time=$(date +%s)
duration=$((end_time - start_time))

# ==================== 阶段3: 按顺序输出结果 ====================

success=0
fail=0

# 按文件名排序读取结果，保证输出顺序与列表顺序一致
for outfile in $(ls "$TEMP_DIR"/*.out 2>/dev/null | sort); do
    cat "$outfile"
    if grep -q "\[OK\]" "$outfile"; then
        success=$((success + 1))
    else
        fail=$((fail + 1))
    fi
done

echo ""
echo -e "${GREEN}========================================${NC}"
echo -e "Completed in ${duration}s: ${GREEN}$success success${NC}, ${RED}$fail failed${NC}"