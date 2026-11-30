#!/usr/bin/env bash
set -Eeuo pipefail

usage() { echo "Usage: $0 down|up|cycle <sec> [--dry-run]"; exit 1; }
[[ $# -lt 1 ]] && usage
action=$1; shift; hold=; dry_run=0
case $action in
  cycle) [[ $# -lt 1 ]] && usage; hold=$1; shift
         [[ $hold =~ ^[0-9]+$ ]] || { echo "seconds must be integer" >&2; exit 1; } ;;
  down|up) ;; *) usage ;;
esac
[[ ${1-} == --dry-run ]] && { dry_run=1; shift || true; }

JOBS=${OSPF_JOBS:-32}
LK=${FPM_LABEL_KEY:-fpm} LV=${FPM_LABEL_VALUE:-enabled} NF=${NAME_FILTER:-^S}
D=(docker); [[ $(id -u) -ne 0 ]] && D=(sudo docker)
NSENTER=(nsenter); [[ $(id -u) -ne 0 ]] && NSENTER=(sudo nsenter)

# ── 一次性获取 容器名→PID 映射 ──
# 用 docker inspect 批量获取，一次 API 调用拿所有 PID
get_targets() {
  local names
  names=$("${D[@]}" ps --format '{{.Names}}' \
    -f "label=${LK}=${LV}" -f "name=${NF}" 2>/dev/null) || true
  [[ -z ${names// } ]] && \
    names=$("${D[@]}" ps --format '{{.Names}}' -f "name=${NF}" 2>/dev/null) || true

  local -a list
  mapfile -t list < <(printf '%s\n' "$names" | awk 'NF' | sort -u)
  [[ ${#list[@]} -eq 0 ]] && return

  # 单次 docker inspect 批量获取所有容器的 PID
  # 输出格式: 容器名 PID
  "${D[@]}" inspect --format '{{.Name}} {{.State.Pid}}' "${list[@]}" 2>/dev/null \
    | sed 's|^/||' | awk '$2 > 0 {print $1, $2}'
}

declare -A PID_MAP=()
declare -a TARGETS=()

while read -r name pid; do
  [[ -z $name ]] && continue
  PID_MAP[$name]=$pid
  TARGETS+=("$name")
done < <(get_targets)

[[ ${#TARGETS[@]} -eq 0 ]] && { echo "No containers."; exit 0; }
echo "Found ${#TARGETS[@]} containers"

# ── dry-run ──
if (( dry_run )); then
  for c in "${TARGETS[@]}"; do
    case $action in
      cycle) echo "[dry-run] nsenter -t ${PID_MAP[$c]} vtysh: down → sleep $hold → up" ;;
      *)     echo "[dry-run] nsenter -t ${PID_MAP[$c]} vtysh: $action" ;;
    esac
  done
  exit 0
fi

tmp=$(mktemp -d /tmp/ospf.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

# ── 生成 worker 脚本 ──
# 接收参数: $1=容器名 $2=PID
# 直接 nsenter 进入容器 namespace 调用 vtysh，绕过整个 docker 栈
gen_worker() {
  local a=$1 f="$tmp/w_${1}.sh"
  local vtysh_args
  case $a in
    down) vtysh_args='-c "conf t" -c "router ospf" -c "passive-interface default" -c "end"  -c "clear ip ospf neighbor"' ;;
    up)   vtysh_args='-c "conf t" -c "router ospf" -c "no passive-interface default" -c "end" ' ;;
  esac

  cat > "$f" <<EOF
#!/bin/sh
name=\$1 pid=\$2
${NSENTER[*]} -t "\$pid" -m -n -p -- vtysh $vtysh_args >/dev/null 2>&1 || :>"${tmp}/fail_\${name}"
EOF
  chmod +x "$f"
  echo "$f"
}

run_all() {
  local a=$1
  local worker
  worker=$(gen_worker "$a")

  # 输出 "容器名 PID" 对，xargs 并行调用 worker
  for c in "${TARGETS[@]}"; do
    echo "$c ${PID_MAP[$c]}"
  done | xargs -n2 -P"$JOBS" "$worker"
}

case $action in
  cycle) run_all down; sleep "$hold"; run_all up ;;
  *)     run_all "$action" ;;
esac

# ── 结果 ──
mapfile -t failures < <(find "$tmp" -maxdepth 1 -name 'fail_*' -type f -printf '%f\n' 2>/dev/null | sed 's/^fail_//' | sort)
if [[ ${#failures[@]} -eq 0 ]]; then
  echo "ospf ${action}: OK (${#TARGETS[@]} containers)"
else
  echo "ospf ${action}: FAIL (${#failures[@]}/${#TARGETS[@]})"
  printf '  %s\n' "${failures[@]}"
  exit 1
fi