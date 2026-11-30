#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
用法:
  sudo ./run_multi_link_route_netlink_delta.sh --links NODE_A:NODE_B[,NODE_C:NODE_D...] [OUT_DIR]

示例:
  sudo ./run_multi_link_route_netlink_delta.sh \
    --links S36_11:S36_12,S20_5:S20_6,S50_17:S51_17

说明:
  - 对多条链路同时执行一次 down 和一次 up
  - 使用 bpftrace 统计 zebra/zebra_dplane 驱动的内核 IPv4 路由变动
  - 输出 down/up 两个阶段各自的 add/remove/total
  - 输出每个卫星的变动分布 per_node.csv

可调环境变量:
  IDLE_MS=5000
  MAX_SEC=180
  PRE_TRIGGER_SEC=1
  SETTLE_SEC=5
  ROUTE_PROTO=188,11
EOF
}

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

if ! command -v bpftrace >/dev/null 2>&1; then
  echo "未安装 bpftrace" >&2
  exit 2
fi

LINK_SPEC=""
OUT_DIR=""

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --links)
      [[ "$#" -ge 2 ]] || { echo "--links 缺少参数" >&2; exit 1; }
      LINK_SPEC="$2"
      shift 2
      ;;
    *)
      if [[ -z "$OUT_DIR" ]]; then
        OUT_DIR="$1"
        shift
      else
        echo "未知参数: $1" >&2
        usage
        exit 1
      fi
      ;;
  esac
done

[[ -n "$LINK_SPEC" ]] || { echo "必须通过 --links 指定链路集合" >&2; usage; exit 1; }

IDLE_MS="${IDLE_MS:-5000}"
MAX_SEC="${MAX_SEC:-180}"
PRE_TRIGGER_SEC="${PRE_TRIGGER_SEC:-1}"
SETTLE_SEC="${SETTLE_SEC:-5}"
ROUTE_PROTO="${ROUTE_PROTO:-188,11}"

if ! [[ "$IDLE_MS" =~ ^[0-9]+$ ]]; then
  echo "非法 IDLE_MS: $IDLE_MS" >&2
  exit 3
fi
if ! [[ "$MAX_SEC" =~ ^[0-9]+$ ]] || (( MAX_SEC <= 0 )); then
  echo "非法 MAX_SEC: $MAX_SEC" >&2
  exit 3
fi
if ! [[ "$PRE_TRIGGER_SEC" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  echo "非法 PRE_TRIGGER_SEC: $PRE_TRIGGER_SEC" >&2
  exit 3
fi
if ! [[ "$SETTLE_SEC" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
  echo "非法 SETTLE_SEC: $SETTLE_SEC" >&2
  exit 3
fi

OUT_DIR="${OUT_DIR:-/tmp/multi_link_route_delta_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$OUT_DIR"

declare -a LINK_NODE_A=()
declare -a LINK_NODE_B=()
declare -a LINK_IF_A=()
declare -a LINK_IF_B=()
declare -a ALL_FAULT_NODES=()

container_pid() {
  docker inspect -f '{{.State.Pid}}' "$1"
}

container_exists() {
  docker container inspect "$1" >/dev/null 2>&1
}

ns_inode_of_pid() {
  local pid="$1"
  local nslink inode
  nslink="$(readlink "/proc/$pid/ns/net" 2>/dev/null || true)"
  inode="${nslink#net:[}"
  inode="${inode%]}"
  [[ "$inode" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$inode"
}

ifname_for() {
  local from="$1" to="$2"
  printf 'v%s_%s\n' "$from" "$to"
}

link_set() {
  local node="$1" ifname="$2" op="$3"
  local pid
  pid="$(container_pid "$node")"
  nsenter -t "$pid" -n ip link set "$ifname" "$op" >/dev/null
}

check_endpoint() {
  local node="$1" peer="$2" ifname
  container_exists "$node" || {
    echo "容器不存在: $node" >&2
    exit 4
  }
  ifname="$(ifname_for "$node" "$peer")"
  docker exec "$node" ip link show "$ifname" >/dev/null 2>&1 || {
    echo "链路接口不存在: $node/$ifname" >&2
    exit 4
  }
}

parse_links() {
  local entry a b ifa ifb
  IFS=',' read -r -a entries <<<"$LINK_SPEC"
  for entry in "${entries[@]}"; do
    entry="${entry// /}"
    [[ -z "$entry" ]] && continue
    [[ "$entry" == *:* ]] || { echo "非法链路格式: $entry" >&2; exit 1; }
    a="${entry%%:*}"
    b="${entry#*:}"
    [[ -n "$a" && -n "$b" ]] || { echo "非法链路格式: $entry" >&2; exit 1; }
    check_endpoint "$a" "$b"
    check_endpoint "$b" "$a"
    ifa="$(ifname_for "$a" "$b")"
    ifb="$(ifname_for "$b" "$a")"
    LINK_NODE_A+=("$a")
    LINK_NODE_B+=("$b")
    LINK_IF_A+=("$ifa")
    LINK_IF_B+=("$ifb")
    ALL_FAULT_NODES+=("$a" "$b")
  done
  ((${#LINK_NODE_A[@]} > 0)) || { echo "未解析到任何链路" >&2; exit 1; }
}

build_proto_cond() {
  local proto_cond="0" p
  IFS=',' read -r -a proto_list <<<"$ROUTE_PROTO"
  for p in "${proto_list[@]}"; do
    p="${p// }"
    [[ -z "$p" ]] && continue
    case "$p" in
      zebra) p=11 ;;
      ospf) p=188 ;;
      kernel) p=2 ;;
    esac
    [[ "$p" =~ ^[0-9]+$ ]] || {
      echo "非法 ROUTE_PROTO: $p" >&2
      exit 3
    }
    proto_cond="$proto_cond || \$proto == $p"
  done
  printf '%s\n' "$proto_cond"
}

build_ns_condition() {
  local cond="0"
  local name pid inode
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    pid="$(container_pid "$name")"
    inode="$(ns_inode_of_pid "$pid")"
    cond="$cond || \$ns == $inode"
  done < <(docker ps --format '{{.Names}}' | grep -E '^S[0-9]+_[0-9]+$' | sort -V)
  printf '%s\n' "$cond"
}

write_node_ns_map() {
  local out_csv="$1"
  local name pid inode
  echo "node,ns_inode" >"$out_csv"
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    pid="$(container_pid "$name")"
    inode="$(ns_inode_of_pid "$pid")"
    printf '%s,%s\n' "$name" "$inode" >>"$out_csv"
  done < <(docker ps --format '{{.Names}}' | grep -E '^S[0-9]+_[0-9]+$' | sort -V)
}

write_bt_program() {
  local program="$1"
  local ns_cond="$2"
  local proto_cond="$3"
  cat >"$program" <<BT
#!/usr/bin/env bpftrace

BEGIN
{
  @add = 0;
  @del = 0;
  @last = 0;
  printf("READY\\n");
}

kprobe:fib_table_insert
{
  \$ns = curtask->nsproxy->net_ns->ns.inum;
  if (!(${ns_cond})) { return; }
  if (comm != "zebra" && comm != "zebra_dplane") { return; }

  \$cfg = (struct fib_config *)arg2;
  \$proto = \$cfg->fc_protocol;
  if (!(${proto_cond})) { return; }

  @add = @add + 1;
  @add_by_ns[\$ns] = count();
  @last = (uint64)nsecs;
}

kprobe:fib_table_delete
{
  \$ns = curtask->nsproxy->net_ns->ns.inum;
  if (!(${ns_cond})) { return; }
  if (comm != "zebra" && comm != "zebra_dplane") { return; }

  \$cfg = (struct fib_config *)arg2;
  \$proto = \$cfg->fc_protocol;
  if (!(${proto_cond})) { return; }

  @del = @del + 1;
  @del_by_ns[\$ns] = count();
  @last = (uint64)nsecs;
}

interval:s:1
{
  \$seen = (uint64)@add + (uint64)@del;
  if (\$seen > 0) {
    \$idle_ms = (uint64)(((uint64)nsecs - (uint64)@last) / 1000000);
    printf("STAT,%llu,%llu,%llu,%llu\\n", (uint64)nsecs, (uint64)@add, (uint64)@del, \$idle_ms);
    if (\$idle_ms > (uint64)${IDLE_MS}) { exit(); }
  }
}

interval:s:${MAX_SEC}
{
  exit();
}

END
{
  printf("FINAL,%llu,%llu,%llu\\n", (uint64)@add, (uint64)@del, (uint64)@last);
  printf("ADD_BY_NS_BEGIN\\n");
  print(@add_by_ns);
  printf("ADD_BY_NS_END\\n");
  printf("DEL_BY_NS_BEGIN\\n");
  print(@del_by_ns);
  printf("DEL_BY_NS_END\\n");
}
BT
}

summary_from_raw() {
  local phase="$1" raw="$2"
  awk -F, -v OFS=',' -v phase="$phase" '
    $1 == "FINAL" {
      add = $2 + 0
      del = $3 + 0
      total = add + del
      print phase, add, del, total
      found = 1
    }
    END {
      if (!found) {
        print phase, 0, 0, 0
      }
    }
  ' "$raw"
}

parse_ns_count_section() {
  local raw="$1"
  local start_marker="$2"
  local end_marker="$3"
  local out_csv="$4"
  awk -v START="$start_marker" -v END_MARK="$end_marker" '
    BEGIN { inside = 0 }
    $0 == START { inside = 1; next }
    $0 == END_MARK { inside = 0; next }
    !inside { next }
    {
      if (match($0, /\[([0-9]+)\]: ([0-9]+)/, m)) {
        print m[1] "," m[2]
      }
    }
  ' "$raw" >"$out_csv"
}

write_per_node_phase_csv() {
  local phase="$1"
  local raw="$2"
  local out_csv="$3"
  local add_tmp del_tmp body_tmp
  add_tmp="$(mktemp /tmp/multi_link_add_ns.XXXXXX)"
  del_tmp="$(mktemp /tmp/multi_link_del_ns.XXXXXX)"
  body_tmp="$(mktemp /tmp/multi_link_body_ns.XXXXXX)"

  parse_ns_count_section "$raw" "ADD_BY_NS_BEGIN" "ADD_BY_NS_END" "$add_tmp"
  parse_ns_count_section "$raw" "DEL_BY_NS_BEGIN" "DEL_BY_NS_END" "$del_tmp"

  awk -F, -v OFS=',' -v phase="$phase" '
    FNR == NR {
      if (NR > 1) {
        node[$2] = $1
        ns_list[++n] = $2
      }
      next
    }
    FILENAME == ARGV[2] {
      add[$1] = $2 + 0
      next
    }
    {
      del[$1] = $2 + 0
    }
    END {
      for (i = 1; i <= n; i++) {
        ns = ns_list[i]
        a = add[ns] + 0
        d = del[ns] + 0
        print phase, node[ns], ns, a, d, a + d
      }
    }
  ' "$OUT_DIR/node_ns.csv" "$add_tmp" "$del_tmp" | sort -t, -k6,6nr -k2,2V >"$body_tmp"

  {
    echo "phase,node,ns_inode,add,remove,total"
    cat "$body_tmp"
  } >"$out_csv"

  rm -f "$add_tmp" "$del_tmp" "$body_tmp"
}

trigger_links() {
  local op="$1"
  local i
  for i in "${!LINK_NODE_A[@]}"; do
    link_set "${LINK_NODE_A[$i]}" "${LINK_IF_A[$i]}" "$op"
    link_set "${LINK_NODE_B[$i]}" "${LINK_IF_B[$i]}" "$op"
  done
}

write_trigger_markers() {
  local phase="$1" raw="$2"
  local i
  for i in "${!LINK_NODE_A[@]}"; do
    printf 'TRIGGER,%s,%s/%s,%s/%s,%(%s)T\n' \
      "$phase" \
      "${LINK_NODE_A[$i]}" "${LINK_IF_A[$i]}" \
      "${LINK_NODE_B[$i]}" "${LINK_IF_B[$i]}" \
      -1 >>"$raw"
  done
}

run_phase() {
  local phase="$1"
  local op="$2"
  local bt="$OUT_DIR/${phase}.bt"
  local raw="$OUT_DIR/${phase}.raw.txt"
  local err="$OUT_DIR/${phase}.bpftrace.err"
  local line ready bt_pid

  write_bt_program "$bt" "$NS_COND" "$PROTO_COND"
  : >"$raw"
  : >"$err"

  ready=0
  coproc BT_PROC { exec bpftrace -q "$bt" 2>>"$err"; }
  bt_pid="${BT_PROC_PID:-0}"
  if [[ "$bt_pid" == "0" ]]; then
    echo "无法启动 bpftrace ($phase)" >&2
    exit 5
  fi

  while IFS= read -r line <&"${BT_PROC[0]}"; do
    printf '%s\n' "$line" >>"$raw"
    if [[ "$ready" == "0" && "$line" == "READY" ]]; then
      ready=1
      sleep "$PRE_TRIGGER_SEC"
      trigger_links "$op"
      write_trigger_markers "$phase" "$raw"
    fi
  done
  wait "$bt_pid" 2>/dev/null || true

  if [[ "$ready" != "1" ]]; then
    echo "bpftrace 未进入 READY 状态，请检查 $err" >&2
    exit 5
  fi

  summary_from_raw "$phase" "$raw" >>"$OUT_DIR/summary.csv"
  write_per_node_phase_csv "$phase" "$raw" "$OUT_DIR/${phase}.per_node.csv"
}

cleanup() {
  local i
  set +e
  for i in "${!LINK_NODE_A[@]}"; do
    if container_exists "${LINK_NODE_A[$i]}" && container_exists "${LINK_NODE_B[$i]}"; then
      link_set "${LINK_NODE_A[$i]}" "${LINK_IF_A[$i]}" up >/dev/null 2>&1 || true
      link_set "${LINK_NODE_B[$i]}" "${LINK_IF_B[$i]}" up >/dev/null 2>&1 || true
    fi
  done
}
trap cleanup EXIT

parse_links
PROTO_COND="$(build_proto_cond)"
NS_COND="$(build_ns_condition)"
write_node_ns_map "$OUT_DIR/node_ns.csv"

fault_nodes_csv="$(printf '%s\n' "${ALL_FAULT_NODES[@]}" | awk 'NF && !seen[$0]++' | paste -sd',' -)"

{
  echo "links=$LINK_SPEC"
  echo "link_count=${#LINK_NODE_A[@]}"
  echo "fault_nodes=$fault_nodes_csv"
  echo "idle_ms=$IDLE_MS"
  echo "max_sec=$MAX_SEC"
  echo "pre_trigger_sec=$PRE_TRIGGER_SEC"
  echo "settle_sec=$SETTLE_SEC"
  echo "route_proto=$ROUTE_PROTO"
} >"$OUT_DIR/meta.env"

echo "phase,add,remove,total" >"$OUT_DIR/summary.csv"

run_phase down down
sleep "$SETTLE_SEC"
run_phase up up

awk 'FNR > 1 { print $0 }' "$OUT_DIR/down.per_node.csv" "$OUT_DIR/up.per_node.csv" >"$OUT_DIR/per_node.tmp"
{
  echo "phase,node,ns_inode,add,remove,total"
  cat "$OUT_DIR/per_node.tmp"
} >"$OUT_DIR/per_node.csv"
rm -f "$OUT_DIR/per_node.tmp"

printf 'out_dir=%s\n' "$OUT_DIR"
cat "$OUT_DIR/summary.csv"
