#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  cat <<'EOF'
Usage:
  check_frr_readiness.sh [options]

Options:
  --name-regex REGEX   Container name regex (default: ^S[0-9]+_[0-9]+$)
  --jobs N             Parallel checks (default: 32)
  --out-csv PATH       Write per-container result CSV
  --require LIST       Comma-separated daemons required in "show daemons"
                       (default: zebra,sharpd,watchfrr)
EOF
  exit 1
}

name_regex='^S[0-9]+_[0-9]+$'
jobs=32
out_csv=""
require_list='zebra,sharpd,watchfrr'

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name-regex) name_regex=$2; shift 2;;
    --jobs) jobs=$2; shift 2;;
    --out-csv) out_csv=$2; shift 2;;
    --require) require_list=$2; shift 2;;
    -h|--help) usage;;
    *) echo "Unknown arg: $1" >&2; usage;;
  esac
done

[[ "$jobs" =~ ^[0-9]+$ ]] || { echo "--jobs must be integer" >&2; exit 1; }
[[ -z "$out_csv" || ${out_csv:0:1} == "/" ]] || { echo "--out-csv must be absolute path" >&2; exit 1; }

D=(docker)
[[ $(id -u) -ne 0 ]] && D=(sudo docker)

mapfile -t targets < <("${D[@]}" ps --format '{{.Names}}' | grep -E "$name_regex" | sort -u || true)
[[ ${#targets[@]} -gt 0 ]] || { echo "No containers matched name-regex=$name_regex" >&2; exit 1; }

tmpdir=$(mktemp -d /tmp/check_frr_readiness.XXXXXX)
trap 'rm -rf "$tmpdir"' EXIT

require_space=$(printf '%s\n' "$require_list" | tr ',' '\n' | awk 'NF')
export REQUIRE_SPACE="$require_space"
export TMPDIR_READINESS="$tmpdir"
export D0="${D[0]}"
export D1="${D[1]:-}"

printf '%s\n' "${targets[@]}" >"$tmpdir/targets.txt"

check_one() {
  local name=$1
  local raw rc ok missing
  if [[ -n "${D1}" ]]; then
    raw=$("$D0" "$D1" exec "$name" vtysh -c 'show daemons' 2>/dev/null || true)
    rc=$?
  else
    raw=$("$D0" exec "$name" vtysh -c 'show daemons' 2>/dev/null || true)
    rc=$?
  fi
  raw=$(printf '%s' "$raw" | tr '\n' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')
  ok=1
  missing=""
  if [[ $rc -ne 0 || -z ${raw// } ]]; then
    ok=0
    missing="vtysh"
  else
    while IFS= read -r daemon; do
      [[ -z ${daemon// } ]] && continue
      if ! grep -Eq "(^|[[:space:]])${daemon}([[:space:]]|$)" <<<"$raw"; then
        ok=0
        if [[ -n "$missing" ]]; then
          missing+=","
        fi
        missing+="$daemon"
      fi
    done <<<"$REQUIRE_SPACE"
  fi
  printf '%s,%s,"%s","%s"\n' "$name" "$ok" "$missing" "$raw" >"$TMPDIR_READINESS/$name.csv"
}

export -f check_one

xargs -r -n1 -P "$jobs" bash -lc 'check_one "$@"' _ <"$tmpdir/targets.txt"

if [[ -n "$out_csv" ]]; then
  mkdir -p "$(dirname "$out_csv")"
  {
    echo 'name,ok,missing,show_daemons'
    cat "$tmpdir"/*.csv | sort
  } >"$out_csv"
fi

python3 - "$tmpdir" "$require_list" <<'PY'
import csv
import sys
from pathlib import Path

tmpdir = Path(sys.argv[1])
required = sys.argv[2]
rows = []
for path in sorted(tmpdir.glob("*.csv")):
    with path.open(newline="", encoding="utf-8") as fh:
        row = next(csv.reader(fh))
        if row and row[0] != "name":
            rows.append(row)

total = len(rows)
ok = sum(1 for r in rows if r[1] == "1")
bad = [r[0] for r in rows if r[1] != "1"]
print(f"required={required}")
print(f"total={total}")
print(f"ok={ok}")
print(f"bad={len(bad)}")
if bad:
    print("bad_sample=" + " ".join(bad[:20]))
    sys.exit(2)
PY
