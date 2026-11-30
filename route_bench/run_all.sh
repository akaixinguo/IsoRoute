#!/bin/bash
# run_all.sh - 一键运行 (增加进度和时间估计)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
RUN_ID="$(date +%Y%m%d_%H%M%S)"

WORK_DIR="${1:-$REPO_ROOT/data/$RUN_ID/fpm_agent_route_bench}"
CONTAINERS="${2:-50}"
ROUTES="${3:-10000}"

# 减少kernel trace的路由数 (bpftrace有开销)
TRACE_ROUTES=$((ROUTES > 5000 ? 5000 : ROUTES))
# 减少scaling test的路由数 (要跑很多轮)
SCALE_ROUTES=$((ROUTES > 3000 ? 3000 : ROUTES))

echo "╔══════════════════════════════════════════════════════╗"
echo "║  Route Install Benchmark                            ║"
echo "║  Work dir: $WORK_DIR"
echo "║  Containers: ${CONTAINERS}                                ║"
echo "║  Routes/container: ${ROUTES}                           ║"
echo "║  Total routes: $((CONTAINERS * ROUTES))                         ║"
echo "╚══════════════════════════════════════════════════════╝"

ts_total=$(date +%s)

echo ""; echo ">>>>> [1/5] Setup"
ts=$(date +%s)
bash "$SCRIPT_DIR/01_setup_env.sh" "$WORK_DIR" "$CONTAINERS"
echo "  Step 1 took $(($(date +%s) - ts))s"

if [ "${ROUTER_FILL_SMOKE:-0}" = "1" ]; then
  echo ""; echo ">>>>> [router] Single-router API smoke test"
  ts=$(date +%s)
  AGENT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
  sudo bash "$AGENT_ROOT/scripts/setup-bpf.sh" >/dev/null
  mkdir -p "$AGENT_ROOT/bin"
  (cd "$AGENT_ROOT" && go build -o "$AGENT_ROOT/bin/fpm-agent" ./cmd/agent)
  sudo "$AGENT_ROOT/bin/fpm-agent" >/tmp/fpm-agent-epoch.log 2>&1 &
  AGENT_PID=$!
  sleep 1
  curl -s "http://127.0.0.1:2621/admin/bench/fill_router?count=${ROUTES}&routers=1&start=20.0.0.0&plen=32&ifindex=2&gw=10.255.0.1" | sed 's/^/  /'
  curl -s "http://127.0.0.1:2621/admin/router/stats?limit=5" | sed 's/^/  /'
  curl -s "http://127.0.0.1:2621/admin/router/inplace_update?count=${ROUTES}&start=20.0.0.0&plen=32&ifindex=2&gw=10.255.0.2&sleep_us=0" | sed 's/^/  /'
  curl -s "http://127.0.0.1:2621/admin/router/stats?limit=5" | sed 's/^/  /'
  sudo kill "$AGENT_PID" 2>/dev/null || true
  wait "$AGENT_PID" 2>/dev/null || true
  echo "  Router step took $(($(date +%s) - ts))s"
fi

# echo ""; echo ">>>>> [2/5] Benchmark (main)"
# ts=$(date +%s)
# bash "$SCRIPT_DIR/02_bench_all.sh" "$WORK_DIR" "$ROUTES" "$CONTAINERS"
# echo "  Step 2 took $(($(date +%s) - ts))s"

echo ""; echo ">>>>> [3/5] Kernel Trace (${TRACE_ROUTES} routes)"
ts=$(date +%s)
bash "$SCRIPT_DIR/03_kernel_trace.sh" "$WORK_DIR" "$TRACE_ROUTES"
echo "  Step 3 took $(($(date +%s) - ts))s"

echo ""; echo ">>>>> [3b/5] parallel Kernel Trace (${TRACE_ROUTES} routes)"
ts=$(date +%s)
bash "$SCRIPT_DIR/03b_parallel_kernel_trace.sh" "$WORK_DIR" "$TRACE_ROUTES" "$CONTAINERS"
echo "  Step 3 took $(($(date +%s) - ts))s"

echo ""; echo ">>>>> [4/5] Scaling Test (${SCALE_ROUTES} routes/container)"
ts=$(date +%s)
bash "$SCRIPT_DIR/04_scaling_test.sh" "$WORK_DIR" "$SCALE_ROUTES"
echo "  Step 4 took $(($(date +%s) - ts))s"

# echo ""; echo ">>>>> [5/5] Analysis"
# ts=$(date +%s)
# python3 "$SCRIPT_DIR/analyze.py" "$WORK_DIR/data"
# echo "  Step 5 took $(($(date +%s) - ts))s"

total_time=$(($(date +%s) - ts_total))
echo ""
echo "╔══════════════════════════════════════════════════════╗"
echo "║  Complete!  Total time: ${total_time}s                     ║"
echo "║  Results: $WORK_DIR/data/analysis_output             ║"
echo "╚══════════════════════════════════════════════════════╝"
