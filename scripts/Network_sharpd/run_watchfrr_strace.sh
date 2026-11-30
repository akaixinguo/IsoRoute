#!/usr/bin/env bash
set -euo pipefail

CONTAINER="${1:-S10_10}"
OUT_PREFIX="/tmp/watchfrr.strace.${CONTAINER}"

WFPID="$(docker top "$CONTAINER" -eo pid,comm 2>/dev/null | awk '$2=="watchfrr"{print $1; exit}')"
if [[ -z "${WFPID}" ]]; then
  echo "watchfrr not found in container: ${CONTAINER}" >&2
  exit 1
fi

echo "container=${CONTAINER}"
echo "watchfrr_host_pid=${WFPID}"
echo "out_prefix=${OUT_PREFIX}"
exec sudo -n strace -ff -o "${OUT_PREFIX}" -tt -f -e trace=network,process -s 128 -p "${WFPID}"
