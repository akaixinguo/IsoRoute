#!/usr/bin/env bash
set -euo pipefail

CONTAINER="${1:-S10_10}"

if [[ "${EUID}" -ne 0 ]]; then
  exec sudo -n -- "$0" "$@"
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BT_FILE="${SCRIPT_DIR}/trace_frr_netlink_subscribe.bt"

if [[ ! -f "${BT_FILE}" ]]; then
  echo "bpftrace program not found: ${BT_FILE}" >&2
  exit 1
fi

INIT_PID="$(docker inspect -f '{{.State.Pid}}' "${CONTAINER}" 2>/dev/null || true)"
if [[ -z "${INIT_PID}" || "${INIT_PID}" == "0" ]]; then
  echo "container not running or not found: ${CONTAINER}" >&2
  exit 1
fi

PIDNS_LINK="$(readlink "/proc/${INIT_PID}/ns/pid" 2>/dev/null || true)"
PIDNS_INO="$(sed -n 's/^pid:\[\([0-9]\+\)\]$/\1/p' <<<"${PIDNS_LINK}")"
if [[ -z "${PIDNS_INO}" ]]; then
  echo "failed to read container pid namespace inode (init_pid=${INIT_PID})" >&2
  exit 1
fi

echo "container=${CONTAINER}"
echo "container_init_pid=${INIT_PID}"
echo "container_pidns_inode=${PIDNS_INO}"

exec bpftrace -q "${BT_FILE}"
