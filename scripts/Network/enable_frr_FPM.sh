#!/bin/bash
# enable-fpm.sh - 并行启用容器的 FPM 配置（支持 mgmt 网络拆分：自动取每容器所在网络的 gateway）

set -Eeuo pipefail

# ==================== 配置区域 ====================
# FPM_ADDRESS:
#   - 默认 "auto"：自动取容器所在 mgmt 网络的 gateway（推荐，适配拆分网络）
#   - 也可显式指定固定 IP：FPM_ADDRESS=10.255.0.1
#   - sudo FPM_ADDRESS=10.255.0.1 ./enable-fpm.sh
FPM_ADDRESS=${FPM_ADDRESS:-"auto"}
# 默认端口（可通过环境变量覆盖）
FPM_PORT=${FPM_PORT:-"2620"}

# 容器筛选：正则（用于 grep -E）
CONTAINER_PREFIX=${CONTAINER_PREFIX:-"^S"}

# 并行度
MAX_PARALLEL=${MAX_PARALLEL:-8}

# 优先选择哪个网络作为 mgmt 网络（按网络名匹配前缀）
MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"frr-mgmt"}

# docker 单次命令超时（秒）
DOCKER_TIMEOUT=${DOCKER_TIMEOUT:-60}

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

docker_t() {
    timeout "$DOCKER_TIMEOUT" docker "$@"
}

ospfd_enabled_in_container() {
    local container="$1"
    local state
    state="$(docker_t exec "$container" sh -c "awk -F= '/^ospfd=/{gsub(/[[:space:]]/, \"\", \$2); print \$2; exit}' /etc/frr/daemons 2>/dev/null" 2>/dev/null || true)"
    [[ "$state" == "yes" ]]
}

# 自动获取容器所在 mgmt 网络的 gateway（即 host 侧地址）
# 返回：gateway IP（如 10.255.4.1）；失败返回空
get_container_fpm_addr_auto() {
    local container="$1"
    local net_names
    net_names="$(docker_t inspect -f '{{range $n,$v := .NetworkSettings.Networks}}{{println $n}}{{end}}' "$container" 2>/dev/null || true)"
    if [[ -z "${net_names// }" ]]; then
        echo ""
        return 0
    fi
    local chosen_net=""
    while read -r n; do
        [[ -z "$n" ]] && continue
        if [[ "$n" =~ ^${MGMT_NET_PREFIX}($|-) ]]; then
            chosen_net="$n"
            break
        fi
        [[ -z "$chosen_net" ]] && chosen_net="$n"
    done <<<"$net_names"
    if [[ -z "$chosen_net" ]]; then
        echo ""
        return 0
    fi
    local gw
    gw="$(docker_t network inspect "$chosen_net" -f '{{if .IPAM.Config}}{{(index .IPAM.Config 0).Gateway}}{{end}}' 2>/dev/null || true)"
    echo "$gw"
}

# 执行单个容器的 FPM 配置
enable_fpm() {
    local container="$1"
    local outfile="$2"

    local addr=""
    if [[ "$FPM_ADDRESS" == "auto" ]]; then
        addr="$(get_container_fpm_addr_auto "$container")"
        if [[ -z "$addr" ]]; then
            echo -e "  ${RED}[FAIL]${NC} $container: cannot determine FPM address (no gateway found; container network?)" > "$outfile"
            return 0
        fi
    else
        addr="$FPM_ADDRESS"
    fi

    # 允许 ip:port 形式，拆分端口覆盖 FPM_PORT
    if [[ "$addr" == *:* ]]; then
        local ip_part="${addr%%:*}"
        local port_part="${addr##*:}"
        if [[ -n "$port_part" ]]; then
            FPM_PORT="$port_part"
        fi
        addr="$ip_part"
    fi

    # IPv4 简单校验（避免把"invalid"等字符串写入 vtysh）
    IFS='.' read -r o1 o2 o3 o4 <<<"$addr"
    for o in "$o1" "$o2" "$o3" "$o4"; do
        if ! [[ "$o" =~ ^[0-9]+$ ]] || (( o < 0 || o > 255 )); then
            echo -e "  ${RED}[FAIL]${NC} $container (fpm=$addr): invalid IPv4 address" > "$outfile"
            return 0
        fi
    done
    if ! [[ "$FPM_PORT" =~ ^[0-9]+$ ]] || (( FPM_PORT < 1 || FPM_PORT > 65535 )); then
        echo -e "  ${RED}[FAIL]${NC} $container: invalid FPM port '$FPM_PORT'" > "$outfile"
        return 0
    fi

    local result
    local -a vtysh_cmd=(
        vtysh
        -c "conf t"
        -c "fpm address $addr"
        -c "no fpm use-next-hop-groups"
        -c "end"
    )
    local mode_note=""
    if [[ "$WRITE_MEMORY_ENABLED" == "yes" ]]; then
        vtysh_cmd+=(-c "write memory")
    else
        mode_note=", skip write memory"
    fi

    if result=$(docker_t exec "$container" "${vtysh_cmd[@]}" 2>&1); then
        echo -e "  ${GREEN}[OK]${NC}   $container (fpm=${addr}${mode_note})" > "$outfile"
    else
        echo -e "  ${RED}[FAIL]${NC} $container (fpm=${addr}): $result" > "$outfile"
    fi
}

# ==================== 主逻辑 ====================

require_root

echo -e "Searching for containers matching regex: ${GREEN}$CONTAINER_PREFIX${NC} ..."

mapfile -t TARGET_CONTAINERS < <(docker ps --format '{{.Names}}' | grep -E "$CONTAINER_PREFIX" | sort || true)

count=${#TARGET_CONTAINERS[@]}

if [ "$count" -eq 0 ]; then
    echo -e "${YELLOW}No containers found matching '$CONTAINER_PREFIX'.${NC}"
    exit 0
fi

echo -e "Found ${GREEN}$count${NC} containers."
echo ""

WRITE_MEMORY_ENABLED=yes
for container in "${TARGET_CONTAINERS[@]}"; do
    if ! ospfd_enabled_in_container "$container"; then
        WRITE_MEMORY_ENABLED=no
        echo -e "${YELLOW}[Guard]${NC} $container has ospfd disabled or missing in /etc/frr/daemons; skip 'write memory' for all containers."
        break
    fi
done

echo -e "${BLUE}[Configuring]${NC} FPM address mode: ${GREEN}$FPM_ADDRESS${NC} (parallelism: $MAX_PARALLEL, mgmt prefix: $MGMT_NET_PREFIX)"
if [[ "$WRITE_MEMORY_ENABLED" == "yes" ]]; then
    echo -e "${BLUE}[Persist]${NC} write memory is enabled."
else
    echo -e "${YELLOW}[Persist]${NC} write memory is disabled for this run."
fi
echo ""

start_time=$(date +%s)

running=0

for i in "${!TARGET_CONTAINERS[@]}"; do
    container="${TARGET_CONTAINERS[$i]}"
    outfile=$(printf "%s/%06d_%s.out" "$TEMP_DIR" "$i" "$container")

    # 控制并行数（保留你原来的 wait -n 逻辑）
    while [ "$running" -ge "$MAX_PARALLEL" ]; do
        wait -n 2>/dev/null || sleep 0.01
        running=$((running - 1))
    done

    enable_fpm "$container" "$outfile" &
    running=$((running + 1))
done

wait

end_time=$(date +%s)
duration=$((end_time - start_time))

# ==================== 输出结果 ====================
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
