#!/bin/bash
# debug_bpftrace.sh - 诊断 bpftrace 问题
echo "=== bpftrace diagnostic ==="

echo "1. Version:"
bpftrace --version 2>&1

echo ""
echo "2. User: $(whoami) (uid=$(id -u))"

echo ""
echo "3. Kernel kprobe support:"
grep CONFIG_KPROBES /boot/config-$(uname -r) 2>/dev/null || echo "  config not found, checking /proc..."
cat /proc/sys/kernel/kptr_restrict
echo "  kptr_restrict = $(cat /proc/sys/kernel/kptr_restrict)"

echo ""
echo "4. Key functions in kallsyms:"
for f in fib_table_insert rtnl_lock rtnl_unlock rtnetlink_rcv_msg \
         __sys_bpf trie_update_elem call_fib_entry_notifiers rt_cache_flush; do
    if grep -qw "$f" /proc/kallsyms 2>/dev/null; then
        echo "  ✓ $f"
    else
        echo "  ✗ $f NOT FOUND"
    fi
done

echo ""
echo "5. Simple kprobe test (3 seconds):"
timeout 5 bpftrace -e '
BEGIN { printf("bpftrace started OK\n"); }
kprobe:do_nanosleep { @cnt = count(); }
END { printf("kprobe captured %lld events\n", @cnt); }
' 2>&1 &
PID=$!
sleep 1
# 触发一些 nanosleep 调用
for i in $(seq 1 5); do sleep 0.01; done
sleep 2
kill -INT $PID 2>/dev/null
wait $PID 2>/dev/null

echo ""
echo "6. FIB kprobe test (5 seconds):"
echo "   (will add+delete a route to trigger)"
timeout 8 bpftrace -e '
BEGIN { printf("TRACE_START\n"); }
kprobe:fib_table_insert {
    printf("KDATA,fib_table_insert,%lld\n", nsecs);
}
kretprobe:fib_table_insert {
    printf("KDATA,fib_table_insert_ret,%lld\n", nsecs);
}
END { printf("TRACE_END\n"); }
' 2>&1 &
PID=$!
sleep 3

# 触发路由操作
ip route add 99.99.99.0/24 via 127.0.0.1 dev lo 2>/dev/null || true
ip route del 99.99.99.0/24 2>/dev/null || true
sleep 2

kill -INT $PID 2>/dev/null
wait $PID 2>/dev/null

echo ""
echo "7. bpftrace printf test:"
timeout 5 bpftrace -e '
BEGIN {
    printf("KDATA,test_func,%lld\n", (int64)12345);
    printf("KPROBE_CSV_END\n");
}
' 2>&1

echo ""
echo "=== diagnostic complete ==="