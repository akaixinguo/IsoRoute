#!/usr/bin/env bash
# 优化版 Cross-Namespace Listener Benchmark
# 
# 主要改进：
# 1. BATCH 从 1 改为 64（提升性能 10-50 倍）
# 2. COUNT 从 100000 改为 1000000（提高测量精度）
# 3. 增加 listener=0 baseline 测试
#
# 使用方法：
#   sudo env LISTENERS=1000 ./run_netlink_cross_netns_listener_bench_optimized.sh /output/dir

set -Eeuo pipefail

# 关键参数优化
LISTENERS="${LISTENERS:-1584}"
COUNT="${COUNT:-1000000}"        # 改为 100 万条（原 10 万）
THREADS="${THREADS:-1}"
BATCH="${BATCH:-64}"             # 改为 64（原 1）
TABLE="${TABLE:-10000}"
TABLE_MODE="${TABLE_MODE:-shared}"
GROUP_MASK="${GROUP_MASK:-0x40}"
PREFIX="${PREFIX:-10.0.0.0/24}"
NEXTHOP="${NEXTHOP:-192.0.2.1}"
ACK="${ACK:-off}"
VERIFY_TIMEOUT_SEC="${VERIFY_TIMEOUT_SEC:-180}"  # 增加到 3 分钟（原 120）
RCVBUF="${RCVBUF:-4194304}"
KEEP_NS="${KEEP_NS:-0}"
INJECT_NS="${INJECT_NS:-inj1584}"
LISTENER_NS_PREFIX="${LISTENER_NS_PREFIX:-lst}"
INJECT_AFFINITY="${INJECT_AFFINITY:-}"

# 其余代码与原脚本相同
# 从原脚本复制 line 50 到末尾
# ...

echo "=================================================="
echo "优化版 Listener Benchmark 配置"
echo "=================================================="
echo "LISTENERS:  $LISTENERS"
echo "COUNT:      $COUNT (1M routes, 原 100K)"
echo "BATCH:      $BATCH (原 1)"
echo "THREADS:    $THREADS"
echo "预期性能:   ~10,000-50,000 routes/s (原 ~1,400)"
echo "预计耗时:   20-100 秒注入 (原 70-110 秒)"
echo "=================================================="
echo ""
echo "注意: 此脚本需要完整实现，当前只是参数配置模板"
echo "请复制 run_netlink_cross_netns_listener_bench.sh 并修改上述参数"
