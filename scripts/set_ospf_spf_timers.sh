#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  echo "Usage: $0 <time1> <time2> <time3>"
}

if [[ $# -ne 3 ]]; then
  usage
  exit 1
fi

t1="$1"
t2="$2"
t3="$3"

is_u32() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 0 )) && (( 10#$1 <= 4294967295 ))
}

if ! is_u32 "$t1" || ! is_u32 "$t2" || ! is_u32 "$t3"; then
  echo "Error: time args must be uint32 numbers" >&2
  usage
  exit 1
fi

docker_t() {
  if [[ "$(id -u)" -eq 0 ]]; then
    docker "$@"
  else
    sudo docker "$@"
  fi
}

mapfile -t all_names < <(docker_t ps --format '{{.Names}}' | grep -E '^S[0-9]+' | sort || true)
if [[ ${#all_names[@]} -eq 0 ]]; then
  echo "Error: no running containers matched '^S[0-9]+'" >&2
  exit 1
fi

containers=()
for n in "${all_names[@]}"; do
  if [[ "$n" =~ ^S[0-9]+_[0-9]+$ ]]; then
    containers+=("$n")
  fi
done
if [[ ${#containers[@]} -eq 0 ]]; then
  echo "Error: no container-mode routers matched '^S[0-9]+_[0-9]+$'" >&2
  exit 1
fi

apply_container() {
  local c="$1"
  docker_t exec "$c" vtysh \
    -c "conf t" \
    -c "router ospf" \
    -c "timers throttle spf ${t1} ${t2} ${t3}" \
    -c "end" \
    -c "write memory" >/dev/null
}

fails=()
for c in "${containers[@]}"; do
  if ! apply_container "$c"; then
    fails+=("$c")
  fi
done

if [[ ${#fails[@]} -ne 0 ]]; then
  printf "Failed containers (%d): %s\n" "${#fails[@]}" "${fails[*]}" >&2
  exit 1
fi

echo "OK: timers throttle spf ${t1} ${t2} ${t3}"
