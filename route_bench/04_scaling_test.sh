#!/bin/bash
# 04_scaling_test.sh - 扩展性测试 (修复清理卡死)
set -euo pipefail

WORK_DIR="${1:-/tmp/route_bench}"
source "$WORK_DIR/config.env"

ROUTES_PER="${2:-5000}"
DATA="$DATA_DIR"
SCALE_DIR="$DATA/scaling"
mkdir -p "$SCALE_DIR"

echo "============================================================"
echo " Scaling Test: routes_per_ns=$ROUTES_PER"
echo "============================================================"

# ---- 快速清理 (从02复用) ----
fast_flush_ns() {
    local ns="$1" idx="$2"
    ip netns del "$ns" 2>/dev/null || true
    ip netns add "$ns"
    local veth_h="vrb_h${idx}" veth_c="vrb_c${idx}"
    ip link del "$veth_h" 2>/dev/null || true
    ip link add "$veth_h" type veth peer name "$veth_c"
    ip link set "$veth_c" netns "$ns"
    local a=$(( (idx - 1) / 250 + 172 )) b=$(( (idx - 1) % 250 + 1 ))
    ip addr add "${a}.${b}.0.1/24" dev "$veth_h" 2>/dev/null || true
    ip link set "$veth_h" up
    ip netns exec "$ns" ip addr add "${a}.${b}.0.2/24" dev "$veth_c"
    ip netns exec "$ns" ip link set "$veth_c" up
    ip netns exec "$ns" ip link set lo up
}

fast_flush_batch() {
    local n="$1" batch=20
    for start in $(seq 1 $batch "$n"); do
        local end=$((start + batch - 1))
        [ "$end" -gt "$n" ] && end="$n"
        for i in $(seq "$start" "$end"); do
            fast_flush_ns "rb_ns${i}" "$i" &
        done
        wait
    done
}

SCALE_CSV="$SCALE_DIR/scaling.csv"
echo "num_containers,mode,parallel,wall_ms,total_cpu_ns,avg_per_route_ns,total_routes" > "$SCALE_CSV"

TEST_POINTS=()
for n in 1 2 4 8 16 32 50 64 80 100; do
    [ "$n" -le "$MAX_CONTAINERS" ] && TEST_POINTS+=("$n")
done
echo "Test points: ${TEST_POINTS[*]}"

for nc in "${TEST_POINTS[@]}"; do
    echo ""
    echo "━━━ $nc containers ━━━"
    total_routes=$((nc * ROUTES_PER))

    # ======== Netlink 串行 ========
    echo -n "  NL serial... "
    nl_cpu=0
    ws=$(date +%s%N)
    for i in $(seq 1 "$nc"); do
        csv="$SCALE_DIR/_tmp_${nc}_${i}.csv"
        ip netns exec "rb_ns${i}" "$BENCH_BIN" netlink "$ROUTES_PER" "$csv" 2>/dev/null
        cpu=$(awk -F',' 'NR>1{s+=$3}END{printf "%.0f",s}' "$csv")
        nl_cpu=$((nl_cpu + cpu))
    done
    we=$(date +%s%N)
    nl_s_wall=$(( (we - ws) / 1000000 ))
    nl_s_avg=$((nl_cpu / total_routes))
    echo "$nc,netlink,serial,$nl_s_wall,$nl_cpu,$nl_s_avg,$total_routes" >> "$SCALE_CSV"
    echo "${nl_s_wall}ms"

    # 快速清理
    fast_flush_batch "$nc"
    rm -f "$SCALE_DIR"/_tmp_${nc}_*.csv

    # ======== Netlink 并行 ========
    echo -n "  NL parallel... "
    pids=()
    ws=$(date +%s%N)
    for i in $(seq 1 "$nc"); do
        csv="$SCALE_DIR/_tmpp_${nc}_${i}.csv"
        ip netns exec "rb_ns${i}" "$BENCH_BIN" netlink "$ROUTES_PER" "$csv" 2>/dev/null &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" 2>/dev/null; done
    we=$(date +%s%N)
    nl_p_wall=$(( (we - ws) / 1000000 ))

    nl_p_cpu=0
    for i in $(seq 1 "$nc"); do
        csv="$SCALE_DIR/_tmpp_${nc}_${i}.csv"
        [ -f "$csv" ] && {
            cpu=$(awk -F',' 'NR>1{s+=$3}END{printf "%.0f",s}' "$csv")
            nl_p_cpu=$((nl_p_cpu + cpu))
        }
    done
    nl_p_avg=$((nl_p_cpu / total_routes))
    echo "$nc,netlink,parallel,$nl_p_wall,$nl_p_cpu,$nl_p_avg,$total_routes" >> "$SCALE_CSV"
    echo "${nl_p_wall}ms"

    # 快速清理
    fast_flush_batch "$nc"
    rm -f "$SCALE_DIR"/_tmpp_${nc}_*.csv

    # ======== eBPF 串行 ========
    echo -n "  eBPF serial... "
    ebpf_cpu=0
    ws=$(date +%s%N)
    for i in $(seq 1 "$nc"); do
        csv="$SCALE_DIR/_tmp_e_${nc}_${i}.csv"
        "$BENCH_BIN" ebpf "$ROUTES_PER" "$csv" 2>/dev/null
        cpu=$(awk -F',' 'NR>1{s+=$3}END{printf "%.0f",s}' "$csv")
        ebpf_cpu=$((ebpf_cpu + cpu))
    done
    we=$(date +%s%N)
    ebpf_s_wall=$(( (we - ws) / 1000000 ))
    ebpf_s_avg=$((ebpf_cpu / total_routes))
    echo "$nc,ebpf,serial,$ebpf_s_wall,$ebpf_cpu,$ebpf_s_avg,$total_routes" >> "$SCALE_CSV"
    echo "${ebpf_s_wall}ms"
    rm -f "$SCALE_DIR"/_tmp_e_${nc}_*.csv

    # ======== eBPF 并行 ========
    echo -n "  eBPF parallel... "
    pids=()
    ws=$(date +%s%N)
    for i in $(seq 1 "$nc"); do
        csv="$SCALE_DIR/_tmpp_e_${nc}_${i}.csv"
        "$BENCH_BIN" ebpf "$ROUTES_PER" "$csv" 2>/dev/null &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" 2>/dev/null; done
    we=$(date +%s%N)
    ebpf_p_wall=$(( (we - ws) / 1000000 ))

    ebpf_p_cpu=0
    for i in $(seq 1 "$nc"); do
        csv="$SCALE_DIR/_tmpp_e_${nc}_${i}.csv"
        [ -f "$csv" ] && {
            cpu=$(awk -F',' 'NR>1{s+=$3}END{printf "%.0f",s}' "$csv")
            ebpf_p_cpu=$((ebpf_p_cpu + cpu))
        }
    done
    ebpf_p_avg=$((ebpf_p_cpu / total_routes))
    echo "$nc,ebpf,parallel,$ebpf_p_wall,$ebpf_p_cpu,$ebpf_p_avg,$total_routes" >> "$SCALE_CSV"
    echo "${ebpf_p_wall}ms"
    rm -f "$SCALE_DIR"/_tmpp_e_${nc}_*.csv

    echo "  Summary: NL s=${nl_s_wall}ms p=${nl_p_wall}ms | eBPF s=${ebpf_s_wall}ms p=${ebpf_p_wall}ms"
done

echo ""
column -t -s',' "$SCALE_CSV"
echo ""
echo "============================================================"
echo " Scaling test complete: $SCALE_CSV"
echo "============================================================"