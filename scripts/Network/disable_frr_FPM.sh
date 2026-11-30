#!/bin/bash
# enable-fpm.sh - 并行启用容器的 FPM 配置

set -e

# ==================== 配置区域 ====================
CONTAINER_PREFIX=${CONTAINER_PREFIX:-"^S"}
MAX_PARALLEL=${MAX_PARALLEL:-8}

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

# 执行单个容器的 FPM 配置
enable_fpm() {
    local container=$1
    local outfile=$2
    local result
    
    if result=$(docker exec "$container" vtysh \
        -c "conf t" \
        -c "no fpm address" \
        -c "end" \
        -c "write memory" 2>&1); then
        echo -e "  ${GREEN}[OK]${NC}   $container" > "$outfile"
    else
        echo -e "  ${RED}[FAIL]${NC} $container: $result" > "$outfile"
    fi
}

# ==================== 主逻辑 ====================

echo -e "Searching for containers matching: ${GREEN}$CONTAINER_PREFIX${NC} ..."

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

echo -e "${BLUE}[Configuring]${NC} Setting FPM address to ${GREEN}$FPM_ADDRESS${NC} (parallelism: $MAX_PARALLEL)..."
echo ""

start_time=$(date +%s)

running=0

for i in "${!TARGET_CONTAINERS[@]}"; do
    container="${TARGET_CONTAINERS[$i]}"
    outfile=$(printf "%s/%03d_%s.out" "$TEMP_DIR" "$i" "$container")
    
    # 控制并行数
    while [ "$running" -ge "$MAX_PARALLEL" ]; do
        wait -n 2>/dev/null || sleep 0.01
        running=$((running - 1))
    done
    
    enable_fpm "$container" "$outfile" &
    running=$((running + 1))
done

# 等待所有任务完成
wait

end_time=$(date +%s)
duration=$((end_time - start_time))

# ==================== 阶段3: 按顺序输出结果 ====================

success=0
fail=0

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