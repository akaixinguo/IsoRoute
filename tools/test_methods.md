
**关键组件**
- IPv4 注入器： [netlink_injector.c](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_injector/netlink_injector.c#L478-L567), [main](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_injector/netlink_injector.c#L1021-L1394)
- IPv6 注入器： [netlink_injector_ipv6.c](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_injector_ipv6/netlink_injector_ipv6.c#L529-L616), [main](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_injector_ipv6/netlink_injector_ipv6.c#L1080-L1454)
- 监听器： [netlink_subscriber.c](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_subscriber/netlink_subscriber.c#L108-L137), [main](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_subscriber/netlink_subscriber.c#L136-L248)
- 监听 group 的关键设置： [netlink_subscriber.c:L126](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_subscriber/netlink_subscriber.c#L126)
- 监听器现在支持“不传 `--netns-fd` 直接在当前 netns 里监听”： [netlink_subscriber.c:L197-L202](file:///home/liu/ebpf_code/fpm-ebpf-agent/tools/netlink_subscriber/netlink_subscriber.c#L197-L202)

**先构建**
```bash
make -C tools/netlink_injector build
make -C tools/netlink_injector_ipv6 build
make -C tools/netlink_subscriber build
```

**一、IPv4/IPv6 路由性能测试流程：扫描不同线程=CPU 数量并绑定核心**
- 目标：测 injector 自身的路由安装能力，不引入 listener 干扰。
- 推荐做法：
  - 每个 family 单独测试
  - 新建 1 个实验 netns
  - 在 netns 内建一对 veth，提供 `--oif` 和 `--nexthop`
  - 扫描 `threads=1/2/4/8/16/32`
  - 同时设置 `--affinity 0-(threads-1)`，做到线程数 = CPU 数，且线程绑核
  - 如果想减少全局表竞争，建议加 `--table-mode per-thread`
  - 每轮先 flush 对应 table，再开始注入
  - 结束后删除 netns/veth

**推荐参数**
- 更贴近“单条消息”成本：`--batch 1`
- 大规模稳定测量：`--count 1000000`
- 线程独立表：`--table-mode per-thread`

**IPv4 样例脚本**
```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT=/home/liu/ebpf_code/fpm-ebpf-agent
BIN="$ROOT/bin/netlink-injector"
NS=bench4
COUNT=1000000
BASE_TABLE=1000

cleanup() {
  sudo ip netns del "$NS" >/dev/null 2>&1 || true
  sudo ip link del h4 >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

sudo ip netns add "$NS"
sudo ip link add h4 type veth peer name n4
sudo ip link set n4 netns "$NS"
sudo ip addr add 192.0.2.1/24 dev h4
sudo ip link set h4 up
sudo ip netns exec "$NS" ip link set lo up
sudo ip netns exec "$NS" ip link set n4 up
sudo ip netns exec "$NS" ip addr add 192.0.2.2/24 dev n4

OIF=$(sudo ip netns exec "$NS" cat /sys/class/net/n4/ifindex)

echo "threads,affinity,routes_per_s,elapsed_s"
for t in 1 2 4 8 16 32; do
  CPUS=$(nproc --all)
  [ "$t" -le "$CPUS" ] || continue
  if [ "$t" -eq 1 ]; then
    AFF=0
  else
    AFF="0-$((t-1))"
  fi

  for ((tab=BASE_TABLE; tab<BASE_TABLE+t; tab++)); do
    sudo ip netns exec "$NS" ip route flush table "$tab" >/dev/null 2>&1 || true
  done

  out=$(sudo ip netns exec "$NS" "$BIN" \
    --mode add \
    --count "$COUNT" \
    --threads "$t" \
    --batch 1 \
    --table "$BASE_TABLE" \
    --table-mode per-thread \
    --base-prefix 10.0.0.0/24 \
    --prefix-mode network \
    --nexthop 192.0.2.1 \
    --oif "$OIF" \
    --ack off \
    --affinity "$AFF" 2>&1)

  rps=$(printf "%s\n" "$out" | sed -n 's/^  routes_per_s: *//p' | tail -n1)
  elapsed=$(printf "%s\n" "$out" | sed -n 's/^  elapsed_s: *//p' | tail -n1)
  echo "$t,$AFF,$rps,$elapsed"
done
```

**IPv6 样例脚本**
```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT=/home/liu/ebpf_code/fpm-ebpf-agent
BIN="$ROOT/bin/netlink-injector-ipv6"
NS=bench6
COUNT=1000000
BASE_TABLE=1000

cleanup() {
  sudo ip netns del "$NS" >/dev/null 2>&1 || true
  sudo ip link del h6 >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

sudo ip netns add "$NS"
sudo ip link add h6 type veth peer name n6
sudo ip link set n6 netns "$NS"
sudo ip addr add 2001:db8:1::1/64 dev h6
sudo ip link set h6 up
sudo ip netns exec "$NS" ip link set lo up
sudo ip netns exec "$NS" ip link set n6 up
sudo ip netns exec "$NS" ip -6 addr add 2001:db8:1::2/64 dev n6

OIF=$(sudo ip netns exec "$NS" cat /sys/class/net/n6/ifindex)

echo "threads,affinity,routes_per_s,elapsed_s"
for t in 1 2 4 8 16 32; do
  CPUS=$(nproc --all)
  [ "$t" -le "$CPUS" ] || continue
  if [ "$t" -eq 1 ]; then
    AFF=0
  else
    AFF="0-$((t-1))"
  fi

  for ((tab=BASE_TABLE; tab<BASE_TABLE+t; tab++)); do
    sudo ip netns exec "$NS" ip -6 route flush table "$tab" >/dev/null 2>&1 || true
  done

  out=$(sudo ip netns exec "$NS" "$BIN" \
    --mode add \
    --count "$COUNT" \
    --threads "$t" \
    --batch 1 \
    --table "$BASE_TABLE" \
    --table-mode per-thread \
    --base-prefix 2001:db8:6000::/64 \
    --prefix-mode network \
    --nexthop 2001:db8:1::1 \
    --oif "$OIF" \
    --ack off \
    --affinity "$AFF" 2>&1)

  rps=$(printf "%s\n" "$out" | sed -n 's/^  routes_per_s: *//p' | tail -n1)
  elapsed=$(printf "%s\n" "$out" | sed -n 's/^  elapsed_s: *//p' | tail -n1)
  echo "$t,$AFF,$rps,$elapsed"
done
```

**二、不同 netns 下做 IPv4/IPv6 路由注入性能测试：不同 listener 数量**
这里“不同 netns”指的是：
- **每个实验 case 用一个全新的 netns**
- 这个 case 内 injector 和所有 listener 在**同一个 netns**
- 不同 case 之间不复用 netns，避免残留路由/进程干扰

**为什么必须这样**
- route/link 的 rtnetlink multicast 是 per-netns 的
- 如果 injector 和 listener 不在同一个 netns，listener 收不到这个 netns 内的事件
- 所以：
  - 单个 case：同 netns
  - 不同 case：不同 netns，串行创建/销毁

**listener group 可选**
- route group
  - IPv4：`0x40`
  - IPv6：`0x400`
- link group
  - 通用：`0x1`

**建议测试维度**
- listener 数：`10 100 500 1000`
- family：`ipv4 ipv6`
- 重复次数：`3`
- count：`100000`
- batch：`1`
- 每轮验证 `/proc/net/netlink` 中实际订阅 socket 数
- 每轮结束强制清理 netns / veth / subscriber

**推荐统一脚本**
下面这个脚本支持：
- family=ipv4/ipv6
- group mask 自定义（route 或 link）
- listener 数扫描
- 重复多次
- 自动验证 `verified_sockets`

```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT=/home/liu/ebpf_code/fpm-ebpf-agent
BIN_SUB="$ROOT/bin/netlink-subscriber"
BIN4="$ROOT/bin/netlink-injector"
BIN6="$ROOT/bin/netlink-injector-ipv6"

COUNT=100000
REPEATS=3
TIMEOUT_S=20
LISTENERS="10 100 500 1000"

GROUP_MASK="${GROUP_MASK:-0x1}"

cleanup_case() {
  local ns="$1" host="$2"
  if sudo ip netns list | awk '{print $1}' | grep -qx "$ns"; then
    for pid in $(sudo ip netns pids "$ns" 2>/dev/null || true); do
      sudo kill -TERM "$pid" >/dev/null 2>&1 || true
    done
    sleep 0.2
    sudo ip netns del "$ns" >/dev/null 2>&1 || true
  fi
  sudo ip link del "$host" >/dev/null 2>&1 || true
}

verify_sockets() {
  local ns="$1" mask="$2"
  sudo ip netns exec "$ns" python3 - <<PY
want = int("$mask", 16)
count = 0
with open('/proc/net/netlink', 'r', encoding='utf-8', errors='replace') as f:
    next(f)
    for line in f:
        p = line.split()
        if len(p) >= 4 and int(p[1], 16) == 0 and int(p[2], 10) != 0 and (int(p[3], 16) & want):
            count += 1
print(count)
PY
}

run_case() {
  local family="$1" listeners="$2" rep="$3"
  local ns host peer cmd nexthop base_prefix table route_count_cmd

  if [ "$family" = ipv4 ]; then
    ns="x4_${listeners}_${rep}"
    host="xh4"
    peer="xn4"
    cmd="$BIN4"
    nexthop="192.0.2.1"
    base_prefix="10.0.0.0/24"
    table=$((10000 + listeners * 10 + rep))
    route_count_cmd="ip route show table $table | wc -l"
  else
    ns="x6_${listeners}_${rep}"
    host="xh6"
    peer="xn6"
    cmd="$BIN6"
    nexthop="2001:db8:1::1"
    base_prefix="2001:db8:6000::/64"
    table=$((20000 + listeners * 10 + rep))
    route_count_cmd="ip -6 route show table $table | wc -l"
  fi

  cleanup_case "$ns" "$host"

  sudo ip netns add "$ns"
  sudo ip link add "$host" type veth peer name "$peer"
  sudo ip link set "$peer" netns "$ns"

  if [ "$family" = ipv4 ]; then
    sudo ip addr add 192.0.2.1/24 dev "$host"
    sudo ip link set "$host" up
    sudo ip netns exec "$ns" ip link set lo up
    sudo ip netns exec "$ns" ip link set "$peer" up
    sudo ip netns exec "$ns" ip addr add 192.0.2.2/24 dev "$peer"
  else
    sudo ip addr add 2001:db8:1::1/64 dev "$host"
    sudo ip link set "$host" up
    sudo ip netns exec "$ns" ip link set lo up
    sudo ip netns exec "$ns" ip link set "$peer" up
    sudo ip netns exec "$ns" ip -6 addr add 2001:db8:1::2/64 dev "$peer"
  fi

  oif=$(sudo ip netns exec "$ns" cat "/sys/class/net/$peer/ifindex")

  pids=()
  for ((i=0; i<listeners; i++)); do
    sudo ip netns exec "$ns" "$BIN_SUB" --groups "$GROUP_MASK" >/dev/null 2>&1 &
    pids+=("$!")
  done

  sleep 1

  verified=$(verify_sockets "$ns" "$GROUP_MASK")

  start_ns=$(date +%s%N)
  if timeout "${TIMEOUT_S}s" sudo ip netns exec "$ns" "$cmd" \
      --mode add \
      --count "$COUNT" \
      --threads 1 \
      --batch 1 \
      --table "$table" \
      --table-mode shared \
      --base-prefix "$base_prefix" \
      --prefix-mode network \
      --nexthop "$nexthop" \
      --oif "$oif" \
      --ack off \
      --affinity 0 >/dev/null 2>&1; then
    status=completed
  else
    rc=$?
    if [ "$rc" -eq 124 ]; then
      status=timeout
    else
      status="error_$rc"
    fi
  fi
  end_ns=$(date +%s%N)

  elapsed_s=$(awk "BEGIN{printf \"%.6f\", ($end_ns-$start_ns)/1000000000}")
  installed=$(sudo ip netns exec "$ns" sh -lc "$route_count_cmd")
  rps=$(awk "BEGIN{printf \"%.2f\", $installed/$elapsed_s}")

  for pid in "${pids[@]}"; do
    sudo kill -TERM "$pid" >/dev/null 2>&1 || true
  done
  for pid in "${pids[@]}"; do
    wait "$pid" >/dev/null 2>&1 || true
  done

  cleanup_case "$ns" "$host"

  printf "%s,%s,%s,%s,%s,%s,%s,%s\n" \
    "$family" "$listeners" "$rep" "$verified" "$status" "$installed" "$elapsed_s" "$rps"
}

echo "family,listeners,repeat,verified_sockets,status,installed_routes,elapsed_s,effective_rps"
for family in ipv4 ipv6; do
  for listeners in $LISTENERS; do
    for rep in $(seq 1 $REPEATS); do
      run_case "$family" "$listeners" "$rep"
    done
  done
done
```

**运行方式**
- 测 route listeners：
```bash
GROUP_MASK=0x40 ./run_listener_matrix.sh
```
只适用于 IPv4 route group；如果要测 IPv6 route group，建议拆 family 跑并把 `GROUP_MASK=0x400`。

- 测 link listeners：
```bash
GROUP_MASK=0x1 ./run_listener_matrix.sh
```

**建议如何解读**
- 如果 group 是 `route`
  - 注入的是路由
  - 同 netns 下 route listener 会收到 `RTM_NEWROUTE/RTM_DELROUTE`
  - 吞吐下降主要反映 route fan-out 成本
- 如果 group 是 `link`
  - listener 真实存在，但不订阅 route 事件
  - 吞吐下降更接近“大量 netlink socket / 进程存在”的背景开销

**建议的输出整理**
推荐最终按这三类并排看：
- 无 listener
- listener 订阅 link
- listener 订阅 route

这样能区分：
- socket / 进程数量本身的开销
- route multicast fan-out 的额外开销

**实践要点**
- 不要用 shell 变量名 `GROUPS`，bash 里这是特殊变量，容易把实验跑坏
- 每轮都验证 `/proc/net/netlink`，不要只看进程数
- 每轮都 fresh netns / fresh veth / fresh table
- listener 和 injector 必须在**同一个 netns**里，才有意义

如果你愿意，我下一步可以把上面两个样例脚本整理成：
- 一个 `thread_scan.sh`
- 一个 `listener_matrix.sh`
并直接写进 `tools/` 目录里，方便你后续重复实验。