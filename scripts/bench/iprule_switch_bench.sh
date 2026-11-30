#!/usr/bin/env bash
set -euo pipefail

cmd="${1:-}"
shift || true

require() {
  command -v "$1" >/dev/null 2>&1
}

die() {
  echo "error: $*" >&2
  exit 1
}

need_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "must run as root"
  fi
}

ns_name() {
  local prefix="$1"
  local i="$2"
  printf "%s%05d" "$prefix" "$i"
}

now_ns() {
  date +%s%N
}

rule_mode=""

rule_set() {
  local ns="$1"
  local pref="$2"
  local table="$3"

  if [[ -z "$rule_mode" ]]; then
    if ip -n "$ns" rule replace pref "$pref" lookup "$table" >/dev/null 2>&1; then
      rule_mode="replace"
      return 0
    fi
    rule_mode="deladd"
  fi

  if [[ "$rule_mode" == "replace" ]]; then
    ip -n "$ns" rule replace pref "$pref" lookup "$table" >/dev/null
    return 0
  fi

  ip -n "$ns" rule del pref "$pref" >/dev/null 2>&1 || true
  ip -n "$ns" rule add pref "$pref" lookup "$table" >/dev/null
}

percentile_from_sorted_file() {
  local file="$1"
  local p="$2"
  awk -v p="$p" '
    { a[NR]=$1 }
    END {
      n=NR
      if (n==0) { print 0; exit }
      pos=int((n-1)*p)+1
      if (pos<1) pos=1
      if (pos>n) pos=n
      print a[pos]
    }' "$file"
}

mean_from_file() {
  local file="$1"
  awk '{ s+=$1; n+=1 } END { if (n==0) {print 0; exit} printf "%.3f\n", s/n }' "$file"
}

usage() {
  cat <<'EOF'
usage:
  iprule_switch_bench.sh single-setup [--ns NAME] [--pref PREF] [--table-a A] [--table-b B] [--routes N]
  iprule_switch_bench.sh single-run   [--ns NAME] [--pref PREF] [--table-a A] [--table-b B] [--iters N] [--out FILE]
  iprule_switch_bench.sh scale-setup  --n N [--prefix PFX] [--pref PREF] [--table-a A] [--table-b B]
  iprule_switch_bench.sh scale-run    --n N [--prefix PFX] [--pref PREF] [--table-a A] [--table-b B] [--mode loop|xargs] [--parallel K]
  iprule_switch_bench.sh cleanup      [--prefix PFX] [--ns NAME]
EOF
}

if ! require ip; then
  die "ip command not found"
fi

case "$cmd" in
  single-setup)
    need_root
    ns="bench0"
    pref="10000"
    table_a="100"
    table_b="101"
    routes="0"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --ns) ns="$2"; shift 2;;
        --pref) pref="$2"; shift 2;;
        --table-a) table_a="$2"; shift 2;;
        --table-b) table_b="$2"; shift 2;;
        --routes) routes="$2"; shift 2;;
        *) die "unknown arg: $1";;
      esac
    done

    ip netns del "$ns" >/dev/null 2>&1 || true
    ip netns add "$ns"
    ip -n "$ns" link set lo up

    ip -n "$ns" route replace unreachable 0.0.0.0/0 table "$table_a"
    ip -n "$ns" route replace blackhole 0.0.0.0/0 table "$table_b"
    rule_set "$ns" "$pref" "$table_a"

    if [[ "$routes" -gt 0 ]]; then
      tmp="$(mktemp)"
      base=$((20<<24))
      for ((i=0;i<routes;i++)); do
        u=$((base+i))
        a=$(( (u>>24) & 255 ))
        b=$(( (u>>16) & 255 ))
        c=$(( (u>>8) & 255 ))
        d=$(( u & 255 ))
        echo "route replace $a.$b.$c.$d/32 dev lo table $table_a" >>"$tmp"
        echo "route replace $a.$b.$c.$d/32 dev lo table $table_b" >>"$tmp"
      done
      ip -n "$ns" -batch "$tmp"
      rm -f "$tmp"
    fi

    echo "ok"
    ;;

  single-run)
    need_root
    ns="bench0"
    pref="10000"
    table_a="100"
    table_b="101"
    iters="1000"
    out=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --ns) ns="$2"; shift 2;;
        --pref) pref="$2"; shift 2;;
        --table-a) table_a="$2"; shift 2;;
        --table-b) table_b="$2"; shift 2;;
        --iters) iters="$2"; shift 2;;
        --out) out="$2"; shift 2;;
        *) die "unknown arg: $1";;
      esac
    done

    tmp_out="${out:-$(mktemp)}"
    : >"$tmp_out"

    rule_set "$ns" "$pref" "$table_a"
    ip -n "$ns" route get 198.18.0.1 >/dev/null 2>&1 || true
    rule_set "$ns" "$pref" "$table_b"
    ip -n "$ns" route get 198.18.0.1 >/dev/null 2>&1 || true

    table="$table_a"
    t0_all="$(now_ns)"
    for ((i=0;i<iters;i++)); do
      if [[ "$table" == "$table_a" ]]; then
        table="$table_b"
      else
        table="$table_a"
      fi
      t0="$(now_ns)"
      rule_set "$ns" "$pref" "$table"
      t1="$(now_ns)"
      echo $((t1-t0)) >>"$tmp_out"
    done
    t1_all="$(now_ns)"

    sorted="$(mktemp)"
    sort -n "$tmp_out" >"$sorted"
    n="$(wc -l <"$sorted" | tr -d ' ')"
    min="$(head -n 1 "$sorted" || echo 0)"
    max="$(tail -n 1 "$sorted" || echo 0)"
    mean="$(mean_from_file "$sorted")"
    p50="$(percentile_from_sorted_file "$sorted" 0.50)"
    p90="$(percentile_from_sorted_file "$sorted" 0.90)"
    p99="$(percentile_from_sorted_file "$sorted" 0.99)"
    total_ms="$(awk -v d=$((t1_all-t0_all)) 'BEGIN{printf "%.3f\n", d/1e6}')"

    echo "{"
    echo "  \"mode\": \"single\","
    echo "  \"ns\": \"${ns}\","
    echo "  \"iters\": ${iters},"
    echo "  \"pref\": ${pref},"
    echo "  \"table_a\": ${table_a},"
    echo "  \"table_b\": ${table_b},"
    echo "  \"total_ms\": ${total_ms},"
    echo "  \"min_ns\": ${min},"
    echo "  \"p50_ns\": ${p50},"
    echo "  \"p90_ns\": ${p90},"
    echo "  \"p99_ns\": ${p99},"
    echo "  \"max_ns\": ${max},"
    echo "  \"mean_ns\": ${mean}"
    echo "}"

    rm -f "$sorted"
    if [[ -z "${out}" ]]; then
      rm -f "$tmp_out"
    fi
    ;;

  scale-setup)
    need_root
    n=""
    prefix="benchns"
    pref="10000"
    table_a="100"
    table_b="101"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --n) n="$2"; shift 2;;
        --prefix) prefix="$2"; shift 2;;
        --pref) pref="$2"; shift 2;;
        --table-a) table_a="$2"; shift 2;;
        --table-b) table_b="$2"; shift 2;;
        *) die "unknown arg: $1";;
      esac
    done
    [[ -n "$n" ]] || die "--n required"

    for ((i=0;i<n;i++)); do
      ns="$(ns_name "$prefix" "$i")"
      ip netns del "$ns" >/dev/null 2>&1 || true
      ip netns add "$ns"
      ip -n "$ns" link set lo up
      ip -n "$ns" route replace unreachable 0.0.0.0/0 table "$table_a"
      ip -n "$ns" route replace blackhole 0.0.0.0/0 table "$table_b"
      rule_set "$ns" "$pref" "$table_a"
    done

    echo "ok"
    ;;

  scale-run)
    need_root
    n=""
    prefix="benchns"
    pref="10000"
    table_a="100"
    table_b="101"
    mode="loop"
    parallel="64"
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --n) n="$2"; shift 2;;
        --prefix) prefix="$2"; shift 2;;
        --pref) pref="$2"; shift 2;;
        --table-a) table_a="$2"; shift 2;;
        --table-b) table_b="$2"; shift 2;;
        --mode) mode="$2"; shift 2;;
        --parallel) parallel="$2"; shift 2;;
        *) die "unknown arg: $1";;
      esac
    done
    [[ -n "$n" ]] || die "--n required"

    first_ns="$(ns_name "$prefix" 0)"
    current_lookup="$(ip -n "$first_ns" rule show pref "$pref" 2>/dev/null | awk '/lookup/ {print $NF; exit}')"
    if [[ "$current_lookup" == "$table_a" ]]; then
      target="$table_b"
    else
      target="$table_a"
    fi

    replace_ok=0
    if ip -n "$first_ns" rule replace pref "$pref" lookup "$target" >/dev/null 2>&1; then
      replace_ok=1
    else
      ip -n "$first_ns" rule del pref "$pref" >/dev/null 2>&1 || true
      ip -n "$first_ns" rule add pref "$pref" lookup "$current_lookup" >/dev/null 2>&1 || true
    fi

    t0="$(now_ns)"
    if [[ "$mode" == "loop" ]]; then
      for ((i=0;i<n;i++)); do
        ns="$(ns_name "$prefix" "$i")"
        if [[ "$replace_ok" -eq 1 ]]; then
          ip -n "$ns" rule replace pref "$pref" lookup "$target" >/dev/null
        else
          ip -n "$ns" rule del pref "$pref" >/dev/null 2>&1 || true
          ip -n "$ns" rule add pref "$pref" lookup "$target" >/dev/null
        fi
      done
    elif [[ "$mode" == "xargs" ]]; then
      tmp_list="$(mktemp)"
      : >"$tmp_list"
      for ((i=0;i<n;i++)); do
        ns="$(ns_name "$prefix" "$i")"
        echo "$ns" >>"$tmp_list"
      done
      if [[ "$replace_ok" -eq 1 ]]; then
        cat "$tmp_list" | xargs -P "$parallel" -n 1 -I{} ip -n {} rule replace pref "$pref" lookup "$target" >/dev/null
      else
        cat "$tmp_list" | xargs -P "$parallel" -n 1 -I{} sh -c 'ip -n "$1" rule del pref "'"$pref"'" >/dev/null 2>&1 || true; ip -n "$1" rule add pref "'"$pref"'" lookup "'"$target"'" >/dev/null' _ {}
      fi
      rm -f "$tmp_list"
    else
      die "unknown mode: $mode"
    fi
    t1="$(now_ns)"

    dur_ns=$((t1-t0))
    dur_ms="$(awk -v d="$dur_ns" 'BEGIN{printf "%.3f\n", d/1e6}')"
    per_ns_us="$(awk -v d="$dur_ns" -v n="$n" 'BEGIN{ if (n==0) {print 0; exit} printf "%.3f\n", (d/n)/1e3 }')"

    echo "{"
    echo "  \"mode\": \"scale\","
    echo "  \"switch_mode\": \"${mode}\","
    echo "  \"n\": ${n},"
    echo "  \"pref\": ${pref},"
    echo "  \"target_table\": ${target},"
    echo "  \"total_ms\": ${dur_ms},"
    echo "  \"avg_us_per_netns\": ${per_ns_us}"
    echo "}"
    ;;

  cleanup)
    need_root
    prefix="benchns"
    ns=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --prefix) prefix="$2"; shift 2;;
        --ns) ns="$2"; shift 2;;
        *) die "unknown arg: $1";;
      esac
    done

    if [[ -n "$ns" ]]; then
      ip netns del "$ns" >/dev/null 2>&1 || true
      echo "ok"
      exit 0
    fi

    while read -r n; do
      if [[ "$n" == "$prefix"* ]]; then
        ip netns del "$n" >/dev/null 2>&1 || true
      fi
    done < <(ip netns list | awk '{print $1}')
    echo "ok"
    ;;

  ""|-h|--help|help)
    usage
    ;;
  *)
    die "unknown command: $cmd"
    ;;
esac
