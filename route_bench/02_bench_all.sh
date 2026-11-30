#!/bin/bash
# 02_bench_all.sh - 基准测试 (修复清理卡死问题)
set -euo pipefail

WORK_DIR="${1:-/tmp/route_bench}"
source "$WORK_DIR/config.env"

ROUTES="${2:-10000}"
NUM_NS="${3:-$MAX_CONTAINERS}"
DATA="$DATA_DIR"
mkdir -p "$DATA/parallel_nl" "$DATA/parallel_ebpf"

echo "============================================================"
echo " Benchmark:  routes=$ROUTES  containers=$NUM_NS"
echo "============================================================"

# ============================================================
# 快速清理函数 (核心修复)
# ============================================================
# 方法1: 直接删除并重建netns (瞬间完成, 避免逐条路由删除)
fast_flush_ns() {
    local ns="$1"
    local idx="$2"

    # 删除整个netns再重建, 比逐条flush快1000倍
    ip netns del "$ns" 2>/dev/null || true
    ip netns add "$ns"

    # 重建 veth
    local veth_h="vrb_h${idx}"
    local veth_c="vrb_c${idx}"
    ip link del "$veth_h" 2>/dev/null || true
    ip link add "$veth_h" type veth peer name "$veth_c"
    ip link set "$veth_c" netns "$ns"

    local a=$(( (idx - 1) / 250 + 172 ))
    local b=$(( (idx - 1) % 250 + 1 ))
    ip addr add "${a}.${b}.0.1/24" dev "$veth_h" 2>/dev/null || true
    ip link set "$veth_h" up
    ip netns exec "$ns" ip addr add "${a}.${b}.0.2/24" dev "$veth_c"
    ip netns exec "$ns" ip link set "$veth_c" up
    ip netns exec "$ns" ip link set lo up
}

# 方法2: 对主netns中的路由, 用ip route flush但加超时保护
flush_default_ns() {
    echo "  Flushing default ns routes (timeout 30s)..."
    timeout 30 ip route flush proto static 2>/dev/null || true
    # 如果超时, 强制用更快的方式: 替换整个路由表
    if [ $? -eq 124 ]; then
        echo "  Flush timeout, using ip route replace trick..."
        ip route flush table main 2>/dev/null || true
    fi
}

# 并行快速清理所有 netns
fast_flush_all_ns() {
    local n="$1"
    echo "  Fast-flushing $n namespaces (delete+recreate)..."
    local ts=$(date +%s)

    # 并行删除+重建 (分批, 每批20个)
    local batch=20
    for start in $(seq 1 $batch "$n"); do
        local end=$((start + batch - 1))
        [ "$end" -gt "$n" ] && end="$n"
        for i in $(seq "$start" "$end"); do
            fast_flush_ns "rb_ns${i}" "$i" &
        done
        wait
    done

    local te=$(date +%s)
    echo "  Flushed $n namespaces in $((te - ts))s"
}

# ============================================================
# Part 1: 基线 (default netns, 单线程)
# ============================================================
echo ""
echo "===== [1/5] Baseline: default netns ====="

echo "  Netlink baseline..."
"$BENCH_BIN" netlink "$ROUTES" "$DATA/baseline_netlink.csv"
flush_default_ns

echo "  eBPF baseline..."
"$BENCH_BIN" ebpf "$ROUTES" "$DATA/baseline_ebpf.csv"

# ============================================================
# Part 2: 各 netns 串行安装
# ============================================================
echo ""
echo "===== [2/5] Serial: per-container install ====="

SERIAL_NL_CSV="$DATA/serial_nl_summary.csv"
SERIAL_EBPF_CSV="$DATA/serial_ebpf_summary.csv"
echo "ns_id,num_routes,total_ms,avg_ns,median_ns,p95_ns,p99_ns,min_ns,max_ns" \
    > "$SERIAL_NL_CSV"
echo "map_id,num_routes,total_ms,avg_ns,median_ns,p95_ns,p99_ns,min_ns,max_ns" \
    > "$SERIAL_EBPF_CSV"

# 统计辅助 awk (可复用)
STATS_AWK='
NR>1 {
    v[NR-2]=$3+0; s+=$3; n++;
    if(n==1||$3<mn) mn=$3;
    if(n==1||$3>mx) mx=$3
}
END {
    for(i=1;i<n;i++){
        k=v[i]; j=i-1;
        while(j>=0 && v[j]>k){ v[j+1]=v[j]; j-- }
        v[j+1]=k
    }
    printf "%d,%d,%.2f,%.0f,%.0f,%.0f,%.0f,%.0f,%.0f\n",
        IDX, n, s/1e6, s/n, v[int(n*0.5)], v[int(n*0.95)], v[int(n*0.99)], mn, mx
}'

for i in $(seq 1 "$NUM_NS"); do
    ns="rb_ns${i}"

    # Netlink
    csv="$DATA/serial_nl_ns${i}.csv"
    ip netns exec "$ns" "$BENCH_BIN" netlink "$ROUTES" "$csv"
    awk -F',' -v IDX="$i" "$STATS_AWK" "$csv" >> "$SERIAL_NL_CSV"

    # eBPF (在主ns运行, 每次创建新map)
    csv="$DATA/serial_ebpf_map${i}.csv"
    "$BENCH_BIN" ebpf "$ROUTES" "$csv"
    awk -F',' -v IDX="$i" "$STATS_AWK" "$csv" >> "$SERIAL_EBPF_CSV"

    if (( i % 10 == 0 )); then echo "  serial: $i / $NUM_NS done"; fi
done

# 串行完成后清理所有netns中的路由
echo "  Cleaning up serial routes..."
fast_flush_all_ns "$NUM_NS"

# ============================================================
# Part 3: 所有容器并行安装 (Netlink)
# ============================================================
echo ""
echo "===== [3/5] Parallel Netlink: $NUM_NS containers simultaneously ====="

pids=()
wall_s=$(date +%s%N)
for i in $(seq 1 "$NUM_NS"); do
    ns="rb_ns${i}"
    csv="$DATA/parallel_nl/ns${i}.csv"
    ip netns exec "$ns" "$BENCH_BIN" netlink "$ROUTES" "$csv" &
    pids+=($!)
done

echo "  Waiting for ${#pids[@]} processes..."
failed=0
for p in "${pids[@]}"; do
    wait "$p" 2>/dev/null || ((failed++))
done
wall_e=$(date +%s%N)
NL_PAR_WALL=$(( (wall_e - wall_s) / 1000000 ))
echo "  Netlink parallel: ${NL_PAR_WALL} ms (${failed} failures)"

# 快速清理: 删除+重建netns (不走 ip route flush!)
echo "  Cleaning up netlink parallel routes..."
fast_flush_all_ns "$NUM_NS"

# ============================================================
# Part 4: 所有容器并行安装 (eBPF)
# ============================================================
echo ""
echo "===== [4/5] Parallel eBPF: $NUM_NS maps simultaneously ====="

pids=()
wall_s=$(date +%s%N)
for i in $(seq 1 "$NUM_NS"); do
    csv="$DATA/parallel_ebpf/map${i}.csv"
    "$BENCH_BIN" ebpf "$ROUTES" "$csv" &
    pids+=($!)
done

echo "  Waiting for ${#pids[@]} processes..."
failed=0
for p in "${pids[@]}"; do
    wait "$p" 2>/dev/null || ((failed++))
done
wall_e=$(date +%s%N)
EBPF_PAR_WALL=$(( (wall_e - wall_s) / 1000000 ))
echo "  eBPF parallel: ${EBPF_PAR_WALL} ms (${failed} failures)"
# eBPF map 在进程退出时自动释放, 无需清理

# ============================================================
# Part 5: 汇总
# ============================================================
echo ""
echo "===== [5/5] Summarizing results ====="

PAR_SUMMARY="$DATA/parallel_summary.csv"
echo "id,mode,num_routes,total_ms,avg_ns,p99_ns" > "$PAR_SUMMARY"

PAR_STATS_AWK='
NR>1 {
    v[NR-2]=$3+0; s+=$3; n++
}
END {
    for(i=1;i<n;i++){
        k=v[i]; j=i-1;
        while(j>=0 && v[j]>k){v[j+1]=v[j]; j--}
        v[j+1]=k
    }
    printf "%d,%s,%d,%.2f,%.0f,%.0f\n",
        IDX, MODE, n, s/1e6, s/n, v[int(n*0.99)]
}'

for i in $(seq 1 "$NUM_NS"); do
    csv_nl="$DATA/parallel_nl/ns${i}.csv"
    csv_ebpf="$DATA/parallel_ebpf/map${i}.csv"

    [ -f "$csv_nl" ] && \
        awk -F',' -v IDX="$i" -v MODE="netlink" "$PAR_STATS_AWK" "$csv_nl" >> "$PAR_SUMMARY"
    [ -f "$csv_ebpf" ] && \
        awk -F',' -v IDX="$i" -v MODE="ebpf" "$PAR_STATS_AWK" "$csv_ebpf" >> "$PAR_SUMMARY"
done

cat > "$DATA/bench_meta.csv" << EOF
key,value
routes_per_ns,$ROUTES
num_containers,$NUM_NS
nl_parallel_wall_ms,$NL_PAR_WALL
ebpf_parallel_wall_ms,$EBPF_PAR_WALL
kernel,$(uname -r)
date,$(date -Iseconds)
EOF

echo ""
echo "  NL parallel:   ${NL_PAR_WALL} ms"
echo "  eBPF parallel: ${EBPF_PAR_WALL} ms"
if [ "$EBPF_PAR_WALL" -gt 0 ]; then
    echo "  Speedup:       $(echo "scale=1; $NL_PAR_WALL / $EBPF_PAR_WALL" | bc)x"
fi
echo ""
echo "============================================================"
echo " Benchmark complete. Data in: $DATA"
echo "============================================================"