#!/usr/bin/env python3
import argparse
import re
import sys
from pathlib import Path


MAP_RE = re.compile(r"^@(?P<map>\w+)\[(?P<key>\d+)\]:\s*(?P<val>-?\d+)\s*$")
SCALAR_RE = re.compile(r"^@(?P<map>\w+):\s*(?P<val>-?\d+)\s*$")


def load_ns_map(path: Path) -> dict[int, str]:
    out: dict[int, str] = {}
    for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        if not line.strip():
            continue
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        name = parts[0]
        try:
            ns = int(parts[1])
        except ValueError:
            continue
        out[ns] = name
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ns-map", required=True)
    ap.add_argument("--bt-out", required=True)
    args = ap.parse_args()

    ns_map = load_ns_map(Path(args.ns_map))
    text = Path(args.bt_out).read_text(encoding="utf-8", errors="ignore")

    cnt: dict[int, int] = {}
    first_ns: dict[int, int] = {}
    last_ns: dict[int, int] = {}
    scalars: dict[str, int] = {}

    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        m = MAP_RE.match(line)
        if m:
            mp = m.group("map")
            key = int(m.group("key"))
            val = int(m.group("val"))
            if mp == "cnt":
                cnt[key] = val
            elif mp == "first_ts":
                first_ns[key] = val
            elif mp == "last_ts":
                last_ns[key] = val
            continue
        m = SCALAR_RE.match(line)
        if m:
            scalars[m.group("map")] = int(m.group("val"))

    print("node\tnetns_inum\troutes\twindow_ms\tfirst_ns\tlast_ns")
    rows = []
    for ns, name in ns_map.items():
        c = cnt.get(ns, 0)
        if c <= 0:
            continue
        f = first_ns.get(ns)
        l = last_ns.get(ns)
        if f is None or l is None:
            continue
        window_ms = (l - f) / 1e6
        rows.append((window_ms, name, ns, c, f, l))

    rows.sort(reverse=True)
    for window_ms, name, ns, c, f, l in rows:
        print(f"{name}\t{ns}\t{c}\t{window_ms:.3f}\t{f}\t{l}")

    gf = scalars.get("first_global")
    gl = scalars.get("last_global")
    gc = scalars.get("cnt_global")
    if gf is not None and gl is not None and gc is not None and gc > 0:
        print()
        print(f"global_routes\t{gc}")
        print(f"global_window_ms\t{(gl-gf)/1e6:.3f}")
        print(f"global_first_ns\t{gf}")
        print(f"global_last_ns\t{gl}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())

