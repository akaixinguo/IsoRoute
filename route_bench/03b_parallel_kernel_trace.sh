#!/bin/bash
# 03b_parallel_kernel_trace.sh
# 多容器并行路由安装时的锁竞争追踪
set -uo pipefail
# 注意: 不用 set -e, 用显式错误处理, 避免 kill/grep 非零退出码导致脚本中断

WORK_DIR="${1:-/tmp/route_bench}"
source "$WORK_DIR/config.env"

ROUTES="${2:-2000}"
NUM_NS="${3:-20}"
TRACE_DIR="$DATA_DIR/kernel_trace_parallel"
mkdir -p "$TRACE_DIR"

echo "============================================================"
echo " Parallel Kernel Trace: ${NUM_NS} containers × ${ROUTES} routes"
echo "============================================================"

# ============================================================
# 辅助函数
# ============================================================

# 安全杀进程
safe_kill() {
    local pid="$1" sig="${2:-INT}"
    kill -"$sig" "$pid" 2>/dev/null || true
}

# 安全等待
safe_wait() {
    local pid="$1"
    wait "$pid" 2>/dev/null || true
}

# 停止 bpftrace
stop_bpftrace() {
    local pid="$1"
    safe_kill "$pid" INT
    # 等最多10秒
    local i
    for i in $(seq 1 10); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 1
    done
    safe_kill "$pid" KILL
    safe_wait "$pid"
}

# 启动 bpftrace 并等待 attach
start_bpftrace() {
    local script="$1" raw_out="$2" err_out="$3"
    
    bpftrace "$script" > "$raw_out" 2> "$err_out" &
    local pid=$!
    echo "  bpftrace PID=$pid"

    echo -n "  Attaching"
    local i attached=0
    for i in $(seq 1 15); do
        sleep 1
        echo -n "."
        # 检查是否已退出
        if ! kill -0 "$pid" 2>/dev/null; then
            echo " DIED EARLY"
            echo "  stderr:"
            head -10 "$err_out" 2>/dev/null | sed 's/^/    /' || true
            echo "BT_PID="
            return 1
        fi
        if grep -q "KPROBE_CSV_START" "$raw_out" 2>/dev/null; then
            attached=1
            echo " OK"
            break
        fi
    done

    if [ "$attached" -eq 0 ]; then
        echo " TIMEOUT (no KPROBE_CSV_START seen)"
        safe_kill "$pid" KILL
        safe_wait "$pid"
        echo "BT_PID="
        return 1
    fi

    echo "BT_PID=$pid"
    return 0
}

# 统计事件数
count_events() {
    local file="$1"
    grep -c '^KDATA,' "$file" 2>/dev/null || echo 0
}

# 创建/重建 netns
setup_ns() {
    local idx="$1"
    local ns="rb_ns${idx}"
    
    ip netns del "$ns" 2>/dev/null || true
    ip netns add "$ns"

    local veth_h="vrb_h${idx}" veth_c="vrb_c${idx}"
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

# 快速清理: 删除所有测试netns然后重建
reset_all_ns() {
    local n="$1"
    echo "  Resetting $n namespaces..."
    local i
    for i in $(seq 1 "$n"); do
        setup_ns "$i" &
        # 每批20个并行
        if (( i % 20 == 0 )); then wait; fi
    done
    wait
    echo "  Reset complete"
}

# ============================================================
# bpftrace 脚本
# ============================================================
cat > "$TRACE_DIR/trace_parallel.bt" << 'EOF'
#!/usr/bin/env bpftrace

BEGIN { printf("KPROBE_CSV_START\n"); }

// rtnetlink_rcv_msg 总耗时
kprobe:rtnetlink_rcv_msg { @rt_s[tid] = nsecs; }
kretprobe:rtnetlink_rcv_msg /@rt_s[tid]/ {
    printf("KDATA,rtnetlink_rcv_msg,%ld\n", (int64)(nsecs - @rt_s[tid]));
    delete(@rt_s[tid]);
}

// RTNL 锁等待 (mutex_lock, CPU sleeping)
kprobe:rtnl_lock { @rl_s[tid] = nsecs; }
kretprobe:rtnl_lock /@rl_s[tid]/ {
    printf("KDATA,rtnl_lock_wait,%ld\n", (int64)(nsecs - @rl_s[tid]));
    @rl_held[tid] = nsecs;
    delete(@rl_s[tid]);
}

// RTNL 锁持有 (CPU working)
kprobe:rtnl_unlock /@rl_held[tid]/ {
    printf("KDATA,rtnl_lock_hold,%ld\n", (int64)(nsecs - @rl_held[tid]));
    delete(@rl_held[tid]);
}

// fib_table_insert
kprobe:fib_table_insert { @fi_s[tid] = nsecs; }
kretprobe:fib_table_insert /@fi_s[tid]/ {
    printf("KDATA,fib_table_insert,%ld\n", (int64)(nsecs - @fi_s[tid]));
    delete(@fi_s[tid]);
}

// call_fib_entry_notifiers
kprobe:call_fib_entry_notifiers { @fn_s[tid] = nsecs; }
kretprobe:call_fib_entry_notifiers /@fn_s[tid]/ {
    printf("KDATA,call_fib_entry_notifiers,%ld\n", (int64)(nsecs - @fn_s[tid]));
    delete(@fn_s[tid]);
}

// rt_cache_flush
kprobe:rt_cache_flush { @rf_s[tid] = nsecs; }
kretprobe:rt_cache_flush /@rf_s[tid]/ {
    printf("KDATA,rt_cache_flush,%ld\n", (int64)(nsecs - @rf_s[tid]));
    delete(@rf_s[tid]);
}

END { printf("KPROBE_CSV_END\n"); }
EOF

echo "  Trace script ready: $TRACE_DIR/trace_parallel.bt"

# ============================================================
# 准备 netns
# ============================================================
echo ""
echo "[1/4] Preparing namespaces..."
reset_all_ns "$NUM_NS"

# ============================================================
# Test A: 单容器 (无锁竞争基线)
# ============================================================
echo ""
echo "===== [2/4] Test A: Single container (no lock contention) ====="

RAW_A="$TRACE_DIR/raw_single.txt"
ERR_A="$TRACE_DIR/err_single.txt"

# 启动 bpftrace
BT_PID=""
eval "$(start_bpftrace "$TRACE_DIR/trace_parallel.bt" "$RAW_A" "$ERR_A")"

if [ -n "$BT_PID" ]; then
    echo "  Running $ROUTES routes in rb_ns1..."
    ip netns exec rb_ns1 "$BENCH_BIN" netlink "$ROUTES" "$TRACE_DIR/bench_single.csv"
    
    echo "  Waiting for bpftrace buffer..."
    sleep 3
    
    echo "  Stopping bpftrace..."
    stop_bpftrace "$BT_PID"
    
    EVT_A=$(count_events "$RAW_A")
    echo "  Captured: $EVT_A events"
else
    echo "  SKIPPED: bpftrace failed to start"
    EVT_A=0
fi

# 清理: 删除重建netns (不用 ip route flush!)
echo "  Cleaning up..."
reset_all_ns "$NUM_NS"

# ============================================================
# Test B: N 容器并行 (有锁竞争)
# ============================================================
echo ""
echo "===== [3/4] Test B: ${NUM_NS} containers parallel (lock contention) ====="

RAW_B="$TRACE_DIR/raw_parallel.txt"
ERR_B="$TRACE_DIR/err_parallel.txt"

BT_PID=""
eval "$(start_bpftrace "$TRACE_DIR/trace_parallel.bt" "$RAW_B" "$ERR_B")"

if [ -n "$BT_PID" ]; then
    echo "  Launching $NUM_NS parallel route installers..."
    pids_bench=()
    wall_s=$(date +%s%N)
    
    for i in $(seq 1 "$NUM_NS"); do
        ns="rb_ns${i}"
        ip netns exec "$ns" "$BENCH_BIN" netlink "$ROUTES" \
            "$TRACE_DIR/bench_par_ns${i}.csv" &
        pids_bench+=($!)
    done
    
    echo "  Waiting for ${#pids_bench[@]} benchmark processes..."
    for p in "${pids_bench[@]}"; do
        safe_wait "$p"
    done
    
    wall_e=$(date +%s%N)
    wall_ms=$(( (wall_e - wall_s) / 1000000 ))
    echo "  All benchmarks done. Wall clock: ${wall_ms} ms"
    
    echo "  Waiting for bpftrace buffer..."
    sleep 5  # 并行场景事件更多, 多等一会
    
    echo "  Stopping bpftrace..."
    stop_bpftrace "$BT_PID"
    
    EVT_B=$(count_events "$RAW_B")
    echo "  Captured: $EVT_B events"
    echo "  Wall clock: $wall_ms ms"
    echo "$wall_ms" > "$TRACE_DIR/parallel_wall_ms.txt"
else
    echo "  SKIPPED: bpftrace failed to start"
    EVT_B=0
    wall_ms=0
fi

# 清理
echo "  Cleaning up..."
for i in $(seq 1 "$NUM_NS"); do
    ip netns del "rb_ns${i}" 2>/dev/null || true
    ip link del "vrb_h${i}" 2>/dev/null || true
done

# ============================================================
# 解析并对比
# ============================================================
echo ""
echo "===== [4/4] Parsing and comparing ====="

# 生成 per-event CSV
for tag in "single:$RAW_A" "parallel:$RAW_B"; do
    label="${tag%%:*}"
    raw="${tag##*:}"
    out="$TRACE_DIR/events_${label}.csv"
    echo "function,duration_ns" > "$out"
    grep '^KDATA,' "$raw" 2>/dev/null | awk -F',' '{print $2","$3}' >> "$out" || true
    n=$(( $(wc -l < "$out") - 1 ))
    echo "  ${label}: $n events → $out"
done

# 汇总对比
BREAKDOWN="$TRACE_DIR/parallel_breakdown.csv"
echo "scenario,function,count,sum_ns,avg_ns,median_ns,min_ns,max_ns" > "$BREAKDOWN"

for tag in "single:$TRACE_DIR/events_single.csv" "parallel:$TRACE_DIR/events_parallel.csv"; do
    sc="${tag%%:*}"
    csv="${tag##*:}"
    awk -F',' -v SC="$sc" '
    NR>1 && $2+0>0 {
        f=$1; d=$2+0; c[f]++; s[f]+=d
        # 收集值用于中位数 (简化: 用avg近似)
        if(!(f in lo)||d<lo[f]) lo[f]=d
        if(!(f in hi)||d>hi[f]) hi[f]=d
    }
    END {
        for(f in c)
            printf "%s,%s,%d,%.0f,%.0f,%.0f,%.0f,%.0f\n",
                SC, f, c[f], s[f], s[f]/c[f], s[f]/c[f], lo[f], hi[f]
    }' "$csv" >> "$BREAKDOWN" || true
done

echo ""
echo "  ╔═════════════════════════════════════════════════════════════════════════════╗"
echo "  ║          SINGLE vs PARALLEL: KERNEL FUNCTION COMPARISON                   ║"
echo "  ╠══════════╦══════════════════════════════════╦═══════╦════════╦════════╦════╣"
echo "  ║ SCENARIO ║ FUNCTION                         ║ COUNT ║AVG(μs) ║MAX(μs) ║    ║"
echo "  ╠══════════╬══════════════════════════════════╬═══════╬════════╬════════╬════╣"

if [ -s "$BREAKDOWN" ] && [ $(wc -l < "$BREAKDOWN") -gt 1 ]; then
    # 按 scenario + sum_ns 排序输出
    tail -n+2 "$BREAKDOWN" | sort -t',' -k1,1 -k4,4rn | awk -F',' '{
        printf "  ║ %-8s ║ %-32s ║ %5d ║ %6.2f ║ %6.0f ║    ║\n",
            $1, $2, $3, $5/1000, $8/1000
    }'
fi
echo "  ╚══════════╩══════════════════════════════════╩═══════╩════════╩════════╩════╝"

# 核心对比: rtnl_lock_wait
echo ""
echo "  ═══════════════════════════════════════════════════════"
echo "  KEY FINDING: RTNL Lock Wait Time"
echo "  ═══════════════════════════════════════════════════════"

for tag in "single:$TRACE_DIR/events_single.csv" "parallel:$TRACE_DIR/events_parallel.csv"; do
    label="${tag%%:*}"
    csv="${tag##*:}"
    awk -F',' -v L="$label" '
    $1 == "rtnl_lock_wait" && $2+0>0 {
        d=$2+0; c++; s+=d
        if(c==1||d<lo) lo=d
        if(c==1||d>hi) hi=d
    }
    END {
        if(c>0) {
            printf "  %-10s  count=%-6d  avg=%8.1f μs  max=%10.0f μs  total=%8.1f ms\n",
                L, c, (s/c)/1000, hi/1000, s/1000000
        } else {
            printf "  %-10s  (no rtnl_lock_wait events)\n", L
        }
    }' "$csv" || true
done

# rtnetlink_rcv_msg 对比
echo ""
echo "  Per-route total processing (rtnetlink_rcv_msg):"
for tag in "single:$TRACE_DIR/events_single.csv" "parallel:$TRACE_DIR/events_parallel.csv"; do
    label="${tag%%:*}"
    csv="${tag##*:}"
    awk -F',' -v L="$label" '
    $1 == "rtnetlink_rcv_msg" && $2+0>0 {
        d=$2+0; c++; s+=d
        if(c==1||d<lo) lo=d
        if(c==1||d>hi) hi=d
    }
    END {
        if(c>0) {
            printf "  %-10s  count=%-6d  avg=%8.1f μs  max=%10.0f μs  total=%8.1f ms\n",
                L, c, (s/c)/1000, hi/1000, s/1000000
        } else {
            printf "  %-10s  (no events)\n", L
        }
    }' "$csv" || true
done

echo ""
if [ "$wall_ms" -gt 0 ]; then
    echo "  Parallel wall-clock: ${wall_ms} ms"
    echo "  Total routes: $((NUM_NS * ROUTES))"
    echo "  Effective rate: $(( NUM_NS * ROUTES * 1000 / wall_ms )) routes/sec"
fi

echo ""
echo "============================================================"
echo " Parallel trace complete"
echo "   Single events: $EVT_A"
echo "   Parallel events: $EVT_B"
echo "   Data: $TRACE_DIR/"
echo "============================================================"