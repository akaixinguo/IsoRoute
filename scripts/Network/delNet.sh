#!/bin/bash
set -Eeuo pipefail

# ================= 可调参数 =================
DOCKER_JOBS=${DOCKER_JOBS:-$(nproc)}   # 自动匹配 CPU 核数
FS_JOBS=${FS_JOBS:-32}
DOCKER_TIMEOUT=${DOCKER_TIMEOUT:-30}   # 缩短：rm -f 不需要太久

# ================= 路径配置 =================
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
NETWORK_DIR="$SCRIPT_DIR/../Network"
BASE_CONFIG_DIR="$NETWORK_DIR/config"

INSTANCE_NAME=${INSTANCE_NAME:-default}
LABEL_KEY=${LABEL_KEY:-"fpm"}

if [[ "$INSTANCE_NAME" == "default" ]]; then
  LABEL_VAL=${LABEL_VAL:-"enabled"}
  MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"frr-mgmt"}
  CONFIG_DIR=${CONFIG_DIR:-"$BASE_CONFIG_DIR"}
else
  LABEL_VAL=${LABEL_VAL:-"$INSTANCE_NAME"}
  MGMT_NET_PREFIX=${MGMT_NET_PREFIX:-"frr-mgmt-${INSTANCE_NAME}"}
  CONFIG_DIR=${CONFIG_DIR:-"$BASE_CONFIG_DIR/$INSTANCE_NAME"}
fi

echo "SCRIPT_DIR=$SCRIPT_DIR"
echo "CONFIG_DIR=$CONFIG_DIR"
echo "INSTANCE_NAME=$INSTANCE_NAME"
echo "LABEL=${LABEL_KEY}=${LABEL_VAL}"
echo "MGMT_NET_PREFIX=$MGMT_NET_PREFIX"

# ================= 获取容器列表 =================
mapfile -t CIDS < <(docker ps -aq --filter "label=${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || true)

if (( ${#CIDS[@]} == 0 )); then
  echo "[INFO] No containers found with label ${LABEL_KEY}=${LABEL_VAL}."
else
  echo "[INFO] Found ${#CIDS[@]} containers to clean."
fi

# ================= 1) 直接 docker rm -f（跳过 stop + 跳过 exec） =================
#
# 关键优化：
#   - 跳过 docker exec pkill：容器马上就要被杀掉，没必要优雅停止内部进程
#   - 跳过 docker stop：docker rm -f = SIGKILL + 移除，比 stop(SIGTERM+等待) 快得多
#   - 批量传参：docker rm -f 支持一次传多个容器 ID，大幅减少 API 调用次数
#
if (( ${#CIDS[@]} > 0 )); then
  echo "[INFO] Force-removing ${#CIDS[@]} containers (parallel batches)..."

  # 每批 20 个容器 ID 传给一个 docker rm -f 调用
  # 并行跑 DOCKER_JOBS 个批次
  printf '%s\n' "${CIDS[@]}" \
    | xargs -r -n 20 -P "$DOCKER_JOBS" \
        timeout "$DOCKER_TIMEOUT" docker rm -f \
    >/dev/null 2>&1 || true

  echo "[INFO] Containers removed."
fi

# ================= 2) 清理 netns 残留链接（仅在确实有残留时做） =================
#
# docker rm -f 正常情况会清理 netns。这里只是防御性检查。
# 优化：直接用 glob 匹配数字命名的链接，不再逐个 inspect 取 PID
#
if [[ -d /var/run/netns ]]; then
  # 如果目录下有纯数字命名的文件/链接（即 PID 形式），批量删除
  found_ns=0
  for f in /var/run/netns/[0-9]*; do
    [[ -e "$f" ]] && { found_ns=1; break; }
  done
  if (( found_ns )); then
    echo "[INFO] Cleaning residual netns links..."
    find /var/run/netns -maxdepth 1 -name '[0-9]*' -print0 \
      | xargs -0 -r -P "$FS_JOBS" rm -f 2>/dev/null || true
  fi
fi

# ================= 3) 清理配置目录（并行 rm） =================
# 优化：文件系统操作与容器删除可以并行，但实际这部分通常很快
echo "[INFO] Cleaning config directories..."
if [[ "$INSTANCE_NAME" == "default" && -d "$CONFIG_DIR" ]]; then
  find "$CONFIG_DIR" -maxdepth 1 -type d \
    -regextype posix-extended -regex ".*/S[0-9]+_[0-9]+$" -print0 \
  | xargs -0 -r -P "$FS_JOBS" rm -rf 2>/dev/null || true
fi

if [[ "$INSTANCE_NAME" == "default" ]]; then
  rm -rf "$CONFIG_DIR/result" \
         "$CONFIG_DIR/selected_links.txt" \
         "$CONFIG_DIR/veth_links.txt" \
         "$CONFIG_DIR/constellation.conf" 2>/dev/null || true
else
  rm -rf "$CONFIG_DIR" 2>/dev/null || true
fi

# ================= 4) 删除管理网络 =================
# 防御：docker daemon 偶发会在 network rm 半死锁，先用短 timeout 保护
# 同时尝试先 disconnect 所有容器再 rm，避免被 zombie endpoint 阻塞
echo "[INFO] Removing docker network (best-effort, timeout-protected)..."
mapfile -t mgmt_nets < <(docker network ls --format '{{.Name}}' 2>/dev/null | grep -E "^${MGMT_NET_PREFIX}($|-)" || true)
for net in "${mgmt_nets[@]}"; do
  [[ -z "$net" ]] && continue
  mapfile -t endp_ids < <(docker network inspect "$net" -f '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null | tr ' ' '\n' | sed '/^$/d' || true)
  for ep in "${endp_ids[@]}"; do
    [[ -z "$ep" ]] && continue
    timeout 10 docker network disconnect -f "$net" "$ep" >/dev/null 2>&1 || true
  done
  timeout 30 docker network rm "$net" >/dev/null 2>&1 || true
done

echo "Done."
