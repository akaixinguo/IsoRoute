#!/bin/bash
set -e  # Exit immediately if a command exits with a non-zero status.
#set -x  # Print commands and their arguments as they are executed.

# echo "Binding script execution to CPU Core 63..."
# sudo taskset -cp 63 $$ > /dev/null

# --- 目录与配置 ---
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network"

# [修改点 1] 将配置目录修改为 Network 下的 config 文件夹
CONFIG_DIR="$NETWORK_DIR/config"

# [修改点 2] 确保该目录存在
if [ ! -d "$CONFIG_DIR" ]; then
    echo "Creating config directory: $CONFIG_DIR"
    mkdir -p "$CONFIG_DIR"
fi

OUTPUT_LINKFILE="$CONFIG_DIR/veth_links.txt"
OUTPUT_CONSTELLATION="$CONFIG_DIR/constellation.conf"

# 参数
PlaneNum=$1
SatPerPlane=$2
delay=$3

if [ "$#" -ne 3 ]; then
    echo "Usage: $0 <PlaneNum> <SatPerPlane> <linkdelay>"
    exit 1
fi

echo "building $PlaneNum x $SatPerPlane constellation, link delay is set to $delay"

# --- FPM 管理网络配置 ---
MGMT_NET_NAME="frr-mgmt"
MGMT_SUBNET="10.255.0.0/16"
MGMT_GATEWAY="10.255.0.1"   # 宿主在 frr-mgmt 上的 IP，也是 FPM Server IP
FPM_LABEL_KEY="fpm"
FPM_LABEL_VALUE="enabled"

# --- 生成 IP & FRR 配置 ---
# [修改点 3] 切换到 config 目录执行 python 脚本，确保生成的文件夹（S1_1等）在 config 目录下
echo "Generating configuration files into $CONFIG_DIR..."
pushd "$CONFIG_DIR" > /dev/null
    python3 "$NETWORK_DIR/ipConfigFile_gen.py" "$PlaneNum" "$SatPerPlane"
    python3 "$NETWORK_DIR/frrConfigFile_gen.py" "$PlaneNum" "$SatPerPlane"
popd > /dev/null

# FRR 镜像
# dockerImageName="frr-ospf-nflood-nage-nkrnl:v2.0"
dockerImageName="frrouting/frr:latest"
DOCKER_LOG_DRIVER="${DOCKER_LOG_DRIVER:-none}"
WATCHFRR_DEBUG="${WATCHFRR_DEBUG:-false}"

if [[ ! -d /var/run/netns  ]]; then
    sudo mkdir -p /var/run/netns
fi

# 确保管理网络存在
echo "--- Step 0: Ensuring Docker mgmt network '$MGMT_NET_NAME' exists ---"
if ! docker network inspect "$MGMT_NET_NAME" &>/dev/null; then
    docker network create \
        --subnet "$MGMT_SUBNET" \
        --gateway "$MGMT_GATEWAY" \
        "$MGMT_NET_NAME"
    echo "  - Docker network '$MGMT_NET_NAME' created"
else
    echo "  - Docker network '$MGMT_NET_NAME' already exists"
fi

# 简单的 dummy0 IP 方案：10.<Plane>.<Sat>.1
lo_ip_for() {
    local plane=$1
    local sat=$2
    echo "10.$plane.$sat.1"
}

# nsenter 辅助（后面要在容器 netns 里改路由与 dummy）
exec_ns() {
    local name=$1; shift
    local pid
    pid=$(sudo docker inspect -f '{{.State.Pid}}' "$name")
    sudo nsenter -t "$pid" -n "$@"
}

# ========== 阶段 1：初始化容器 ==========
for PlaneIndex in $(seq 1 "$PlaneNum"); do
    for SatIndex in $(seq 1 "$SatPerPlane"); do
        container_name="S${PlaneIndex}_${SatIndex}"

        # 结果目录也会随 CONFIG_DIR 变更到 Network/config/result 下
        echo "making result directory: $CONFIG_DIR/result/$container_name"
        if [[ -d "$CONFIG_DIR/result/$container_name" ]]; then
            sudo rm -rf "$CONFIG_DIR/result/$container_name/"
        fi
        mkdir -p "$CONFIG_DIR/result/$container_name"
        
        echo "Checking if container $container_name exists..."
        if [ "$(docker ps -a -q -f name=^/${container_name}$)" ]; then
            echo "Container $container_name already exists."
            echo "Skipping container $container_name."
            continue
        else
            echo "Creating $container_name"
            # [修改点 4] 这里的挂载路径使用的是 $CONFIG_DIR，因此会自动指向 Network/config/...
            docker run \
              -d \
              --log-driver="$DOCKER_LOG_DRIVER" \
              --privileged \
              --name="$container_name" \
              --cpuset-cpus="0-7" \
              --network "$MGMT_NET_NAME" \
              -e watchfrr_debug="$WATCHFRR_DEBUG" \
              --label "$FPM_LABEL_KEY=$FPM_LABEL_VALUE" \
              -v "$CONFIG_DIR/$container_name/frr:/etc/frr" \
              -v "$CONFIG_DIR/result/$container_name:/var/result" \
              "$dockerImageName"

            container_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_name")

            if [ "$container_PID" != "0" ] && [ -n "$container_PID" ]; then
                sudo mkdir -p /var/run/netns
                sudo rm -f "/var/run/netns/$container_PID"
                sudo ln -s "/proc/$container_PID/ns/net" "/var/run/netns/$container_PID"
                echo "Netns for $container_name with PID $container_PID created."
            else
                echo "Failed to get PID for $container_name or container is not running."
                continue
            fi
        fi

        # === 在容器内配置：管理路由 + dummy0 + default ===
        dummy_ip=$(lo_ip_for "$PlaneIndex" "$SatIndex")
        echo "Configuring mgmt & dummy0 for $container_name (dummy_ip=$dummy_ip)"

        # 1) 删除 Docker 默认路由（default via 10.255.0.1 dev eth0）
        exec_ns "$container_name" ip route del default || true

        # 2) 添加到宿主 FPM IP 的 /32 路由，走 eth0
        exec_ns "$container_name" ip route add "$MGMT_GATEWAY/32" dev eth0 || true

        # 3) 创建 dummy0，并为lo分配 IP
        exec_ns "$container_name" ip link add dummy0 type dummy 2>/dev/null || true
        # exec_ns "$container_name" ip addr add "$dummy_ip/32" dev dummy0 2>/dev/null || true
        exec_ns "$container_name" ip addr add "$dummy_ip/32" dev lo 2>/dev/null || true
        exec_ns "$container_name" ip link set dummy0 up

        # 4) 设置 default 经 dummy0（业务流量→dummy0→tc→eBPF）
        exec_ns "$container_name" ip route add default dev dummy0 src "$dummy_ip" 2>/dev/null || true
    done
done

echo
# 初始化拓扑信息输出文件
if [ -f "$OUTPUT_CONSTELLATION" ]; then
    echo "already exist"
    rm "$OUTPUT_CONSTELLATION"
else
    echo "create"
fi
touch "$OUTPUT_CONSTELLATION"
echo "PlaneNum, SatPerPlane, delay" >>"$OUTPUT_CONSTELLATION"
echo "$PlaneNum, $SatPerPlane, $delay" >>"$OUTPUT_CONSTELLATION"

if [ -f "$OUTPUT_LINKFILE" ]; then
    echo "already exist"
    rm "$OUTPUT_LINKFILE"
else
    echo "create"
fi
touch "$OUTPUT_LINKFILE"

# ========== 阶段 2：Inner Orbit（水平链路） ==========
for PlaneIndex in $(seq 1 "$PlaneNum"); do
    for SatIndex in $(seq 1 "$SatPerPlane"); do
        container_1_Name="S${PlaneIndex}_${SatIndex}"

        if [[ $SatIndex -eq 1 && $SatPerPlane -gt 1 ]]; then
            container_2_Name="S${PlaneIndex}_${SatPerPlane}"
        else
            container_2_Name="S${PlaneIndex}_$((SatIndex-1))"
        fi
        container_1_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_1_Name")
        container_2_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_2_Name")

        veth1="v${container_1_Name}_${container_2_Name}"
        veth2="v${container_2_Name}_${container_1_Name}"

        if sudo ip netns exec "$container_1_PID" ip link show | grep -q "$veth1"; then
            echo "Veth pair $veth1 and $veth2 already exists. Skipping creation."
            continue
        else
            sudo ip link add "$veth1" type veth peer name "$veth2"
            sudo ip link set "$veth1" netns "$container_1_PID"
            sudo ip link set "$veth2" netns "$container_2_PID"

            sudo ip netns exec "$container_1_PID" tc qdisc add dev "$veth1" \
                root netem delay "$delay"
            sudo ip netns exec "$container_2_PID" tc qdisc add dev "$veth2" \
                root netem delay "$delay"

            ipconf_file_1="$CONFIG_DIR/$container_1_Name/veth_ip.conf"
            ipconf_file_2="$CONFIG_DIR/$container_2_Name/veth_ip.conf"

            ip1=$(grep -w "$veth1" "$ipconf_file_1" | awk '{print $2}')
            ip2=$(grep -w "$veth2" "$ipconf_file_2" | awk '{print $2}')

            sudo ip netns exec "$container_1_PID" ip addr add "$ip1" dev "$veth1"
            sudo ip netns exec "$container_2_PID" ip addr add "$ip2" dev "$veth2"

            echo "$veth1 and $veth2 is created"
            echo "$veth1" >> "$OUTPUT_LINKFILE"
        fi
    done
done

# ========== 阶段 3：Inter Orbit（垂直链路） ==========
for SatIndex in $(seq 1 "$SatPerPlane"); do
    for PlaneIndex in $(seq 1 "$PlaneNum"); do
        container_1_Name="S${PlaneIndex}_${SatIndex}"

        if [[ $PlaneIndex -eq 1 && $PlaneNum -gt 1 ]]; then
            container_2_Name="S${PlaneNum}_${SatIndex}"
        else
            container_2_Name="S$((PlaneIndex-1))_${SatIndex}"
        fi
        container_1_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_1_Name")
        container_2_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_2_Name")

        veth1="v${container_1_Name}_${container_2_Name}"
        veth2="v${container_2_Name}_${container_1_Name}"

        if sudo ip netns exec "$container_1_PID" ip link show | grep -q "$veth1"; then
            echo "Veth pair $veth1 and $veth2 already exists. Skipping creation."
            continue
        else
            sudo ip link add "$veth1" type veth peer name "$veth2"
            sudo ip link set "$veth1" netns "$container_1_PID"
            sudo ip link set "$veth2" netns "$container_2_PID"

            sudo ip netns exec "$container_1_PID" tc qdisc add dev "$veth1" \
                    root netem delay "$delay"
            sudo ip netns exec "$container_2_PID" tc qdisc add dev "$veth2" \
                    root netem delay "$delay"

            ipconf_file_1="$CONFIG_DIR/$container_1_Name/veth_ip.conf"
            ipconf_file_2="$CONFIG_DIR/$container_2_Name/veth_ip.conf"

            ip1=$(grep -w "$veth1" "$ipconf_file_1" | awk '{print $2}')
            ip2=$(grep -w "$veth2" "$ipconf_file_2" | awk '{print $2}')

            sudo ip netns exec "$container_1_PID" ip addr add "$ip1" dev "$veth1"
            sudo ip netns exec "$container_2_PID" ip addr add "$ip2" dev "$veth2"

            echo "$veth1 and $veth2 is created"
            echo "$veth1" >> "$OUTPUT_LINKFILE"
        fi
    done
done

# ========== 阶段 4：把所有 veth 链路置 up ==========
for PlaneIndex in $(seq 1 "$PlaneNum"); do
    for SatIndex in $(seq 1 "$SatPerPlane"); do
        container_1_Name="S${PlaneIndex}_${SatIndex}"

        if [[ $SatIndex -eq 1 && $SatPerPlane -gt 1 ]]; then
            container_2_Name="S${PlaneIndex}_${SatPerPlane}"
        else
            container_2_Name="S${PlaneIndex}_$((SatIndex-1))"
        fi
        container_1_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_1_Name")
        container_2_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_2_Name")

        veth1="v${container_1_Name}_${container_2_Name}"
        veth2="v${container_2_Name}_${container_1_Name}"

        if sudo ip netns exec "$container_1_PID" ip link show | grep -q "$veth1"; then
            sudo ip netns exec "$container_1_PID" ip link set "$veth1" up
            sudo ip netns exec "$container_2_PID" ip link set "$veth2" up
            echo "$veth1 and $veth2 is up"
        else
            echo "$veth1 and $veth2 does not exist"
        fi
    done
done

for SatIndex in $(seq 1 "$SatPerPlane"); do
    for PlaneIndex in $(seq 1 "$PlaneNum"); do
        container_1_Name="S${PlaneIndex}_${SatIndex}"

        if [[ $PlaneIndex -eq 1 && $PlaneNum -gt 1 ]]; then
            container_2_Name="S${PlaneNum}_${SatIndex}"
        else
            container_2_Name="S$((PlaneIndex-1))_${SatIndex}"
        fi
        container_1_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_1_Name")
        container_2_PID=$(sudo docker inspect -f '{{.State.Pid}}' "$container_2_Name")

        veth1="v${container_1_Name}_${container_2_Name}"
        veth2="v${container_2_Name}_${container_1_Name}"

        if sudo ip netns exec "$container_1_PID" ip link show | grep -q "$veth1"; then
            sudo ip netns exec "$container_1_PID" ip link set "$veth1" up
            sudo ip netns exec "$container_2_PID" ip link set "$veth2" up
            echo "$veth1 and $veth2 is up"
        else
            echo "$veth1 and $veth2 does not exist"
        fi
    done
done

echo "############### NET is built (FRR+FPM+dummy) #################"
