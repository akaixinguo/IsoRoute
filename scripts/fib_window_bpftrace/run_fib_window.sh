#!/usr/bin/env bash
set -Eeuo pipefail

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "需要 root 权限运行：sudo $0 ..." >&2
  exit 1
fi

TRIGGER_MODE=${1:-none}          # none|link-flap|redistribute-static
TARGET=${2:-S1_1}                # for redistribute-static: container; for link-flap: "1_1-1_2"
DURATION_SEC=${3:-60}
IDLE_MS=${4:-5000}
PROTO_FILTER=${5:-""}            # empty means no filter, else e.g. "11,188"
HEAD_LINES=${HEAD_LINES:-60}

BASE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PARSER="$BASE_DIR/parse_fib_window.py"
TICKLE="$BASE_DIR/../Testing/tickleLink.sh"

KEEP_TMP="${KEEP_TMP:-0}"
TMP_DIR="$(mktemp -d "/tmp/fib-window-bt.XXXXXX")"
trap '[[ "$KEEP_TMP" == "1" ]] || rm -rf "$TMP_DIR"' EXIT

chmod +x "$PARSER" >/dev/null 2>&1 || true

if ! command -v bpftrace >/dev/null 2>&1; then
  echo "未安装 bpftrace" >&2
  exit 2
fi

mapfile -t NODES < <(docker ps --format '{{.Names}}' | grep -E '^S[0-9]+_[0-9]+$' | sort)
if [[ "${#NODES[@]}" -eq 0 ]]; then
  echo "未找到形如 S<i>_<j> 的容器" >&2
  exit 3
fi

ns_map="$TMP_DIR/netns_map.tsv"
rm -f "$ns_map"
for n in "${NODES[@]}"; do
  pid="$(docker inspect -f '{{.State.Pid}}' "$n" 2>/dev/null || true)"
  [[ -z "${pid// }" || "$pid" == "0" ]] && continue
  link="$(readlink "/proc/$pid/ns/net" 2>/dev/null || true)"
  inum="${link#net:[}"
  inum="${inum%]}"
  [[ "$inum" =~ ^[0-9]+$ ]] || continue
  echo -e "${n}\t${inum}" >>"$ns_map"
done

bt="$TMP_DIR/fib_window.bt"
out="$TMP_DIR/bpftrace.out"
err="$TMP_DIR/bpftrace.err"

proto_cond="1"
if [[ -n "${PROTO_FILTER// }" ]]; then
  IFS=',' read -r -a protos <<<"$PROTO_FILTER"
  proto_cond="0"
  for p in "${protos[@]}"; do
    p="${p// }"
    [[ -z "${p}" ]] && continue
    proto_cond="$proto_cond || \$proto == $p"
  done
fi

cat >"$bt" <<BT
BEGIN
{
  @first_global = 0;
  @last_global = 0;
  @cnt_global = 0;
  printf("READY\\n");
}

kprobe:fib_table_insert
{
  \$ns = curtask->nsproxy->net_ns->ns.inum;
  \$ts = nsecs;
  \$proto = ((struct fib_config *)arg2)->fc_protocol;
  if (!(${proto_cond})) {
    return;
  }

  @cnt[\$ns] = @cnt[\$ns] + 1;
  if (@first_ts[\$ns] == 0) { @first_ts[\$ns] = \$ts; }
  if (\$ts > @last_ts[\$ns]) { @last_ts[\$ns] = \$ts; }

  @cnt_global = @cnt_global + 1;
  if (@first_global == 0) { @first_global = \$ts; }
  if (\$ts > @last_global) { @last_global = \$ts; }
}

interval:s:1
{
  if (@cnt_global > 0) {
    \$window = (@last_global - @first_global) / 1000000;
    \$idle = (nsecs - @last_global) / 1000000;
    printf("routes=%lld window=%lldms idle=%lldms\\n", @cnt_global, \$window, \$idle);
    if (\$idle > ${IDLE_MS}) { exit(); }
  }
}

interval:s:${DURATION_SEC}
{
  exit();
}

END
{
  print(@cnt);
  print(@first_ts);
  print(@last_ts);
  print(@first_global);
  print(@last_global);
  print(@cnt_global);
}
BT

: >"$out"
: >"$err"

trigger() {
  case "$TRIGGER_MODE" in
    none)
      return 0
      ;;
    link-flap)
      a="${TARGET%-*}"
      b="${TARGET#*-}"
      bash "$TICKLE" "$a" "$b" down >/dev/null
      sleep 2
      bash "$TICKLE" "$a" "$b" up >/dev/null
      return 0
      ;;
    redistribute-static)
      docker exec "$TARGET" vtysh -c "conf t" -c "router ospf" -c "redistribute static" -c "end" >/dev/null
      return 0
      ;;
    *)
      echo "TRIGGER_MODE 只能是 none|link-flap|redistribute-static" >&2
      return 1
      ;;
  esac
}

triggered=0
coproc BT { bpftrace -q "$bt" 2>>"$err"; }
bt_pid=$!

while IFS= read -r line <&"${BT[0]}"; do
  echo "$line" >>"$out"
  if [[ "$triggered" == "0" && "$line" == "READY" ]]; then
    triggered=1
    trigger || true
  fi
done

wait "$bt_pid" || true

if [[ "$HEAD_LINES" == "0" ]]; then
  python3 "$PARSER" --ns-map "$ns_map" --bt-out "$out"
else
  python3 "$PARSER" --ns-map "$ns_map" --bt-out "$out" | head -n "$HEAD_LINES"
fi
echo
echo "tmp_dir=$TMP_DIR"
