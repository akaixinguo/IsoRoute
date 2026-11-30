#!/bin/bash
# 03_kernel_trace.sh - 内核函数耗时分解
set -euo pipefail

WORK_DIR="${1:-/tmp/route_bench}"
source "$WORK_DIR/config.env"

ROUTES="${2:-5000}"
DATA="$DATA_DIR"
TRACE_DIR="$DATA/kernel_trace"
mkdir -p "$TRACE_DIR"

echo "============================================================"
echo " Kernel Function Tracing (routes=$ROUTES)"
echo "============================================================"

# ============================================================
# [1/7] 探测内核函数
# ============================================================
echo "[1/7] Probing kernel functions..."

exists_in_kallsyms() {
    grep -qw "$1" /proc/kallsyms 2>/dev/null
}

# Netlink 路径
FIB_INSERT="";  exists_in_kallsyms fib_table_insert          && FIB_INSERT="fib_table_insert"
FIB_NOTIFY="";  exists_in_kallsyms call_fib_entry_notifiers   && FIB_NOTIFY="call_fib_entry_notifiers"
RT_FLUSH="";    exists_in_kallsyms rt_cache_flush             && RT_FLUSH="rt_cache_flush"
NL_BCAST="";    exists_in_kallsyms netlink_broadcast          && NL_BCAST="netlink_broadcast"

# eBPF 路径 — 按优先级选择可追踪的内部函数
BPF_SYSCALL=""; exists_in_kallsyms __sys_bpf                  && BPF_SYSCALL="__sys_bpf"
MAP_UPDATE="";  exists_in_kallsyms map_update_elem            && MAP_UPDATE="map_update_elem"
BPF_MAP_UPD=""; exists_in_kallsyms bpf_map_update_value       && BPF_MAP_UPD="bpf_map_update_value"

echo "  Netlink path:"
echo "    fib_table_insert:          ${FIB_INSERT:-NOT FOUND}"
echo "    call_fib_entry_notifiers:  ${FIB_NOTIFY:-NOT FOUND}"
echo "    rt_cache_flush:            ${RT_FLUSH:-NOT FOUND}"
echo "    netlink_broadcast:         ${NL_BCAST:-NOT FOUND}"
echo ""
echo "  eBPF path:"
echo "    __sys_bpf:                 ${BPF_SYSCALL:-NOT FOUND}"
echo "    map_update_elem:           ${MAP_UPDATE:-NOT FOUND}"
echo "    bpf_map_update_value:      ${BPF_MAP_UPD:-NOT FOUND}"
echo "    trie_update_elem:          SKIPPED (notrace/inlined)"

# ============================================================
# [2/7] 生成 Netlink 追踪脚本
# ============================================================
echo ""
echo "[2/7] Generating Netlink trace script..."

NL_BT="$TRACE_DIR/trace_netlink.bt"
cat > "$NL_BT" << 'EOF'
#!/usr/bin/env bpftrace

BEGIN { printf("KPROBE_CSV_START\n"); }

kprobe:rtnetlink_rcv_msg { @rt_s[tid] = nsecs; }
kretprobe:rtnetlink_rcv_msg /@rt_s[tid]/ {
    printf("KDATA,rtnetlink_rcv_msg,%ld\n", (int64)(nsecs - @rt_s[tid]));
    delete(@rt_s[tid]);
}

kprobe:rtnl_lock { @rl_s[tid] = nsecs; }
kretprobe:rtnl_lock /@rl_s[tid]/ {
    printf("KDATA,rtnl_lock_wait,%ld\n", (int64)(nsecs - @rl_s[tid]));
    @rl_held[tid] = nsecs;
    delete(@rl_s[tid]);
}

kprobe:rtnl_unlock /@rl_held[tid]/ {
    printf("KDATA,rtnl_lock_hold,%ld\n", (int64)(nsecs - @rl_held[tid]));
    delete(@rl_held[tid]);
}
EOF

[ -n "$FIB_INSERT" ] && cat >> "$NL_BT" << 'EOF'

kprobe:fib_table_insert { @fi_s[tid] = nsecs; }
kretprobe:fib_table_insert /@fi_s[tid]/ {
    printf("KDATA,fib_table_insert,%ld\n", (int64)(nsecs - @fi_s[tid]));
    delete(@fi_s[tid]);
}
EOF

[ -n "$FIB_NOTIFY" ] && cat >> "$NL_BT" << 'EOF'

kprobe:call_fib_entry_notifiers { @fn_s[tid] = nsecs; }
kretprobe:call_fib_entry_notifiers /@fn_s[tid]/ {
    printf("KDATA,call_fib_entry_notifiers,%ld\n", (int64)(nsecs - @fn_s[tid]));
    delete(@fn_s[tid]);
}
EOF

[ -n "$RT_FLUSH" ] && cat >> "$NL_BT" << 'EOF'

kprobe:rt_cache_flush { @rf_s[tid] = nsecs; }
kretprobe:rt_cache_flush /@rf_s[tid]/ {
    printf("KDATA,rt_cache_flush,%ld\n", (int64)(nsecs - @rf_s[tid]));
    delete(@rf_s[tid]);
}
EOF

[ -n "$NL_BCAST" ] && cat >> "$NL_BT" << 'EOF'

kprobe:netlink_broadcast { @nb_s[tid] = nsecs; }
kretprobe:netlink_broadcast /@nb_s[tid]/ {
    printf("KDATA,netlink_broadcast,%ld\n", (int64)(nsecs - @nb_s[tid]));
    delete(@nb_s[tid]);
}
EOF

cat >> "$NL_BT" << 'EOF'

END { printf("KPROBE_CSV_END\n"); }
EOF

echo "  Generated: $NL_BT ($(wc -l < "$NL_BT") lines)"

# ============================================================
# [3/7] 生成 eBPF 追踪脚本
# ============================================================
echo "[3/7] Generating eBPF trace script..."

EBPF_BT="$TRACE_DIR/trace_ebpf.bt"

# __sys_bpf 追踪 syscall 层
# map_update_elem 追踪内部分发层 (替代不可追踪的 trie_update_elem)
cat > "$EBPF_BT" << 'EOF'
#!/usr/bin/env bpftrace

BEGIN { printf("KPROBE_CSV_START\n"); }
EOF

[ -n "$BPF_SYSCALL" ] && cat >> "$EBPF_BT" << 'EOF'

// __sys_bpf: 整个 BPF syscall (仅 MAP_UPDATE_ELEM=2)
kprobe:__sys_bpf /arg0 == 2/ { @bs_s[tid] = nsecs; }
kretprobe:__sys_bpf /@bs_s[tid]/ {
    printf("KDATA,bpf_syscall_update,%ld\n", (int64)(nsecs - @bs_s[tid]));
    delete(@bs_s[tid]);
}
EOF

[ -n "$MAP_UPDATE" ] && cat >> "$EBPF_BT" << 'EOF'

// map_update_elem: 内部map更新分发 (替代不可追踪的trie_update_elem)
kprobe:map_update_elem { @mu_s[tid] = nsecs; }
kretprobe:map_update_elem /@mu_s[tid]/ {
    printf("KDATA,map_update_elem,%ld\n", (int64)(nsecs - @mu_s[tid]));
    delete(@mu_s[tid]);
}
EOF

[ -n "$BPF_MAP_UPD" ] && cat >> "$EBPF_BT" << 'EOF'

// bpf_map_update_value: 更底层的map更新
kprobe:bpf_map_update_value { @bv_s[tid] = nsecs; }
kretprobe:bpf_map_update_value /@bv_s[tid]/ {
    printf("KDATA,bpf_map_update_value,%ld\n", (int64)(nsecs - @bv_s[tid]));
    delete(@bv_s[tid]);
}
EOF

cat >> "$EBPF_BT" << 'EOF'

END { printf("KPROBE_CSV_END\n"); }
EOF

echo "  Generated: $EBPF_BT ($(wc -l < "$EBPF_BT") lines)"
echo "  Content:"
cat "$EBPF_BT" | sed 's/^/    /'

# ============================================================
# [4/7] 验证
# ============================================================
echo ""
echo "[4/7] Validating scripts..."

validate_bt() {
    local script="$1" name="$2"
    echo -n "  $name: "
    local tmpout=$(mktemp) tmperr=$(mktemp)

    bpftrace "$script" > "$tmpout" 2> "$tmperr" &
    local pid=$!

    local ok=0
    for i in $(seq 1 10); do
        sleep 1
        if ! kill -0 "$pid" 2>/dev/null; then
            if grep -qiE "error|cannot attach" "$tmperr" 2>/dev/null; then
                echo "FAILED"
                cat "$tmperr" | head -5 | sed 's/^/    /'
                rm -f "$tmpout" "$tmperr"
                return 1
            fi
            echo "OK (exited)"
            rm -f "$tmpout" "$tmperr"
            return 0
        fi
        if grep -q "KPROBE_CSV_START" "$tmpout" 2>/dev/null; then
            ok=1; break
        fi
    done

    kill -INT "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    [ "$ok" -eq 1 ] && echo "OK (attached)" || echo "OK (slow attach)"
    rm -f "$tmpout" "$tmperr"
    return 0
}

NL_OK=0; EBPF_OK=0
validate_bt "$NL_BT"   "Netlink" && NL_OK=1
validate_bt "$EBPF_BT" "eBPF"   && EBPF_OK=1

# ============================================================
# [5/7] & [6/7] 运行追踪
# ============================================================

run_trace() {
    local step="$1" bt_script="$2" raw_out="$3" err_out="$4"
    local bench_mode="$5" bench_csv="$6" label="$7"

    echo "[$step] $label trace ($ROUTES routes)..."

    bpftrace "$bt_script" > "$raw_out" 2> "$err_out" &
    local pid=$!
    echo "  bpftrace PID=$pid"

    # 等 attach
    echo -n "  Attaching"
    local attached=0
    for i in $(seq 1 15); do
        sleep 1; echo -n "."
        if ! kill -0 "$pid" 2>/dev/null; then
            echo " DIED"
            echo "  stderr:"; head -10 "$err_out" | sed 's/^/    /'
            return 1
        fi
        if grep -q "KPROBE_CSV_START" "$raw_out" 2>/dev/null; then
            attached=1; echo " OK"; break
        fi
    done
    if [ "$attached" -eq 0 ]; then
        echo " TIMEOUT"
        kill -KILL "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
        return 1
    fi

    # benchmark
    echo "  Running benchmark..."
    "$BENCH_BIN" "$bench_mode" "$ROUTES" "$bench_csv"

    # 等缓冲
    sleep 3

    # 停止
    echo "  Stopping bpftrace..."
    kill -INT "$pid" 2>/dev/null || true
    for i in $(seq 1 15); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true

    local ndata=$(grep -c '^KDATA,' "$raw_out" 2>/dev/null || echo 0)
    echo "  Captured: $ndata events"
    return 0
}

NL_RAW="$TRACE_DIR/raw_netlink.txt"
NL_ERR="$TRACE_DIR/raw_netlink_stderr.txt"
EBPF_RAW="$TRACE_DIR/raw_ebpf.txt"
EBPF_ERR="$TRACE_DIR/raw_ebpf_stderr.txt"

if [ "$NL_OK" -eq 1 ]; then
    run_trace "5/7" "$NL_BT" "$NL_RAW" "$NL_ERR" \
              "netlink" "$TRACE_DIR/bench_during_nl_trace.csv" "Netlink"
    timeout 20 ip route flush proto static 2>/dev/null || true
else
    echo "[5/7] SKIPPED"; : > "$NL_RAW"
fi

if [ "$EBPF_OK" -eq 1 ]; then
    run_trace "6/7" "$EBPF_BT" "$EBPF_RAW" "$EBPF_ERR" \
              "ebpf" "$TRACE_DIR/bench_during_ebpf_trace.csv" "eBPF"
else
    echo "[6/7] SKIPPED"; : > "$EBPF_RAW"
fi

# ============================================================
# [7/7] 解析
# ============================================================
echo "[7/7] Parsing..."

NL_EVENTS="$TRACE_DIR/nl_events.csv"
echo "function,duration_ns" > "$NL_EVENTS"
grep '^KDATA,' "$NL_RAW" 2>/dev/null | awk -F',' '{print $2","$3}' >> "$NL_EVENTS"
NL_EV=$(( $(wc -l < "$NL_EVENTS") - 1 ))

EBPF_EVENTS="$TRACE_DIR/ebpf_events.csv"
echo "function,duration_ns" > "$EBPF_EVENTS"
grep '^KDATA,' "$EBPF_RAW" 2>/dev/null | awk -F',' '{print $2","$3}' >> "$EBPF_EVENTS"
EBPF_EV=$(( $(wc -l < "$EBPF_EVENTS") - 1 ))

BREAKDOWN="$TRACE_DIR/kernel_breakdown.csv"
echo "path,function,count,sum_ns,avg_ns,min_ns,max_ns,p50_ns,p99_ns" > "$BREAKDOWN"

aggregate() {
    local path="$1" csv="$2"
    awk -F',' -v P="$path" '
    NR>1 && $2+0>0 {
        f=$1; d=$2+0; c[f]++; s[f]+=d
        if(!(f in lo)||d<lo[f]) lo[f]=d
        if(!(f in hi)||d>hi[f]) hi[f]=d
    }
    END {
        for(f in c)
            printf "%s,%s,%d,%.0f,%.0f,%.0f,%.0f,0,0\n",
                P,f,c[f],s[f],s[f]/c[f],lo[f],hi[f]
    }' "$csv"
}

[ "$NL_EV" -gt 0 ]   && aggregate "netlink" "$NL_EVENTS" >> "$BREAKDOWN"
[ "$EBPF_EV" -gt 0 ] && aggregate "ebpf" "$EBPF_EVENTS"  >> "$BREAKDOWN"

echo ""
echo "  ╔═══════════════════════════════════════════════════════════════════════╗"
echo "  ║ KERNEL FUNCTION BREAKDOWN                                           ║"
echo "  ╠══════════╦══════════════════════════════════╦═══════╦═════════╦══════╣"
echo "  ║ PATH     ║ FUNCTION                         ║ COUNT ║ SUM(μs) ║AVG ns║"
echo "  ╠══════════╬══════════════════════════════════╬═══════╬═════════╬══════╣"

ROWS=$(( $(wc -l < "$BREAKDOWN") - 1 ))
if [ "$ROWS" -gt 0 ]; then
    tail -n+2 "$BREAKDOWN" | sort -t',' -k1,1 -k4,4rn | awk -F',' '{
        printf "  ║ %-8s ║ %-32s ║ %5d ║ %7.1f ║ %4.0f ║\n",
            $1, $2, $3, $4/1000, $5
    }'

    echo "  ╠══════════╬══════════════════════════════════╬═══════╬═════════╬══════╣"

    # Netlink 总计
    NL_TOTAL=$(awk -F',' '$1=="netlink" && $2=="rtnetlink_rcv_msg" {print $4/1000}' "$BREAKDOWN")
    EBPF_TOTAL=$(awk -F',' '$1=="ebpf" && $2=="bpf_syscall_update" {print $4/1000}' "$BREAKDOWN")

    echo "  ║ TOTAL    ║ netlink kernel time              ║       ║ ${NL_TOTAL:-?} ║      ║"
    echo "  ║ TOTAL    ║ ebpf kernel time                 ║       ║ ${EBPF_TOTAL:-?} ║      ║"

    if [ -n "$NL_TOTAL" ] && [ -n "$EBPF_TOTAL" ]; then
        RATIO=$(echo "$NL_TOTAL / $EBPF_TOTAL" | bc -l 2>/dev/null | xargs printf "%.1f" 2>/dev/null || echo "?")
        echo "  ║ RATIO   ║ netlink / ebpf                   ║       ║  ${RATIO}x  ║      ║"
    fi
else
    echo "  ║   (no data captured)                                              ║"
fi

echo "  ╚══════════╩══════════════════════════════════╩═══════╩═════════╩══════╝"
echo ""
echo "  Events captured: netlink=$NL_EV  ebpf=$EBPF_EV"
echo "  Files: $TRACE_DIR/"
echo "============================================================"