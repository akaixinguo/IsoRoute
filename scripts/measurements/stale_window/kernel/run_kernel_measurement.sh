#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

MODE="${1:-}"
OUT_DIR="${2:-}"
RUNS="${3:-}"

SCALE="${SCALE:-1}"
PREPARE_FIRST="${PREPARE_FIRST:-1}"
FLOWSET_MODE="${FLOWSET_MODE:-fault_edge_only}"
BUILD_SUBDIR="${BUILD_SUBDIR:-build}"
SINGLE_SUBDIR="${SINGLE_SUBDIR:-single}"
REPEAT_SUBDIR="${REPEAT_SUBDIR:-repeat}"
PRECHECK_FIRST="${PRECHECK_FIRST:-1}"
PRECHECK_TIMEOUT_SEC="${PRECHECK_TIMEOUT_SEC:-180}"
PRECHECK_POLL_SEC="${PRECHECK_POLL_SEC:-5}"
PRECHECK_INITIAL_SETTLE_SEC="${PRECHECK_INITIAL_SETTLE_SEC:-30}"

usage() {
  cat <<EOF
usage:
  sudo $0 single OUT_DIR
  sudo $0 repeat OUT_DIR RUNS

One-shot wrapper for the UDP-based kernel stale-window workflow.

Default behavior:
  1. run clean build to produce a preserved topology and meta.env
  2. run single or repeat UDP measurement on that topology

Environment knobs:
  PREPARE_FIRST=1|0      whether to run clean build before measurement
  PRECHECK_FIRST=1|0     whether to wait for kernel-route precheck readiness
  PRECHECK_INITIAL_SETTLE_SEC
                         wait before the first precheck attempt after build
  PRECHECK_TIMEOUT_SEC   default: $PRECHECK_TIMEOUT_SEC
  PRECHECK_POLL_SEC      default: $PRECHECK_POLL_SEC
  SCALE=1                background scale passed to run_ospf_clean_build.sh
  FLOWSET_MODE=...       fault_edge_only | fault_adjacent | all
  META_ENV_PATH=...      explicit meta.env when PREPARE_FIRST=0
  BUILD_SUBDIR=build     build output subdir under OUT_DIR
  SINGLE_SUBDIR=single   single-run output subdir under OUT_DIR
  REPEAT_SUBDIR=repeat   repeat-run output subdir under OUT_DIR
EOF
}

if [[ "$MODE" == "-h" || "$MODE" == "--help" || -z "$MODE" ]]; then
  usage
  exit 0
fi

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "请使用 root 运行。" >&2
  exit 1
fi

case "$MODE" in
  single)
    if [[ -z "$OUT_DIR" ]]; then
      echo "single 模式需要 OUT_DIR" >&2
      usage >&2
      exit 2
    fi
    ;;
  repeat)
    if [[ -z "$OUT_DIR" || -z "$RUNS" ]]; then
      echo "repeat 模式需要 OUT_DIR 和 RUNS" >&2
      usage >&2
      exit 2
    fi
    if ! [[ "$RUNS" =~ ^[0-9]+$ ]] || (( RUNS <= 0 )); then
      echo "RUNS 必须是正整数" >&2
      exit 2
    fi
    ;;
  *)
    echo "未知模式: $MODE" >&2
    usage >&2
    exit 2
    ;;
esac

mkdir -p "$OUT_DIR"

BUILD_DIR="$OUT_DIR/$BUILD_SUBDIR"
SCALE4="$(printf '%04d' "$SCALE")"
DEFAULT_META_ENV="$BUILD_DIR/scale_${SCALE4}/meta.env"
META_ENV_PATH="${META_ENV_PATH:-$DEFAULT_META_ENV}"

if [[ "$PREPARE_FIRST" == "1" ]]; then
  SCALE="$SCALE" bash "$SCRIPT_DIR/run_ospf_clean_build.sh" "$BUILD_DIR"
fi

if [[ ! -f "$META_ENV_PATH" ]]; then
  echo "缺少 meta.env: $META_ENV_PATH" >&2
  exit 2
fi

export FLOWSET_MODE

wait_for_precheck_ready() {
  local precheck_csv="$BUILD_DIR/precheck_${FLOWSET_MODE}.csv"
  local deadline_ns
  deadline_ns="$(python3 - "$PRECHECK_TIMEOUT_SEC" <<'PY'
import sys
import time
print(time.monotonic_ns() + int(float(sys.argv[1]) * 1_000_000_000))
PY
)"
  while true; do
    if bash "$SCRIPT_DIR/precheck_faultadj_flowset.sh" "$META_ENV_PATH" "$precheck_csv"; then
      return 0
    fi
    if python3 - "$deadline_ns" <<'PY'
import sys
import time
raise SystemExit(0 if time.monotonic_ns() > int(sys.argv[1]) else 1)
PY
    then
      echo "kernel precheck did not become ready before timeout" >&2
      echo "latest precheck csv: $precheck_csv" >&2
      return 1
    fi
    sleep "$PRECHECK_POLL_SEC"
  done
}

if [[ "$PRECHECK_FIRST" == "1" ]]; then
  if (( PRECHECK_INITIAL_SETTLE_SEC > 0 )); then
    echo "等待 ${PRECHECK_INITIAL_SETTLE_SEC}s 后再开始 kernel precheck..." >&2
    sleep "$PRECHECK_INITIAL_SETTLE_SEC"
  fi
  wait_for_precheck_ready
fi

if [[ "$MODE" == "single" ]]; then
  bash "$SCRIPT_DIR/run_ospf_fault_recovery_test.sh" "$OUT_DIR/$SINGLE_SUBDIR" "$META_ENV_PATH"
else
  REPEATS="$RUNS" bash "$SCRIPT_DIR/run_ospf_representative_flowset.sh" "$OUT_DIR/$REPEAT_SUBDIR" "$META_ENV_PATH"
fi
