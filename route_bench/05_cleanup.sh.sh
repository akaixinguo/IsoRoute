#!/bin/bash
# 05_cleanup.sh - 清理测试环境
set -euo pipefail
WORK_DIR="${1:-/tmp/route_bench}"
source "$WORK_DIR/config.env" 2>/dev/null || true

echo "Cleaning up..."
for i in $(seq 1 "${MAX_CONTAINERS:-100}"); do
    ns="rb_ns${i}"
    ip link del "vrb_h${i}" 2>/dev/null || true
    ip netns del "$ns" 2>/dev/null || true
done
echo "Done. Data preserved in $WORK_DIR/data"