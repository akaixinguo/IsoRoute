#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PAPER_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PAPER_DIR}/.." && pwd)"

TARGET_SCRIPT="${REPO_ROOT}/scripts/measurements/run_route_injector_listener_bpftrace_suite.sh"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  bash "${TARGET_SCRIPT}" "$@" || true
  exit 0
fi

exec bash "${TARGET_SCRIPT}" "$@"
