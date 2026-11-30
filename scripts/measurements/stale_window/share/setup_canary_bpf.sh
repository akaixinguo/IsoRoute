#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
BPF_DIR="$PROJECT_DIR/bpf"
PIN_PATH="${PIN_PATH:-/sys/fs/bpf/fpm_canary}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

cd "$BPF_DIR"
make canary_switch.bpf.o

if ! mount | grep -q ' /sys/fs/bpf '; then
  mount -t bpf bpf /sys/fs/bpf
fi

rm -rf "$PIN_PATH"
mkdir -p "$PIN_PATH"

bpftool prog load canary_switch.bpf.o "$PIN_PATH/prog" pinmaps "$PIN_PATH"

echo "pinned canary program at $PIN_PATH"
