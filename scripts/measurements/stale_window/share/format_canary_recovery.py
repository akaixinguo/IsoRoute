#!/usr/bin/env python3

from __future__ import annotations

import argparse
import json
import socket
from pathlib import Path


def raw_to_bytes(raw):
    if isinstance(raw, list):
        return bytes(int(item, 16) if isinstance(item, str) else int(item) for item in raw)
    if isinstance(raw, int):
        return raw.to_bytes((raw.bit_length() + 7) // 8 or 1, "little")
    raise ValueError(f"unsupported raw payload: {raw!r}")


def parse_flow_key(entry):
    formatted = entry.get("formatted", {})
    if isinstance(formatted, dict) and isinstance(formatted.get("key"), dict):
        key = formatted["key"]
        return (
            socket.inet_ntoa(int(key["src_ip"]).to_bytes(4, "little")),
            socket.inet_ntoa(int(key["dst_ip"]).to_bytes(4, "little")),
            int(key["src_port"]),
            int(key["dst_port"]),
        )
    raw = raw_to_bytes(entry.get("key"))
    if len(raw) < 12:
        raise ValueError(f"recovery key too short: {len(raw)}")
    return (
        socket.inet_ntoa(raw[0:4]),
        socket.inet_ntoa(raw[4:8]),
        int.from_bytes(raw[8:10], "little"),
        int.from_bytes(raw[10:12], "little"),
    )


def parse_recovery_value(entry):
    formatted = entry.get("formatted", {})
    if isinstance(formatted, dict) and isinstance(formatted.get("value"), dict):
        value = formatted["value"]
        return {
            "first_recovered_ns": int(value.get("first_recovered_ns", 0)),
            "stable_recovered_ns": int(value.get("stable_recovered_ns", 0)),
            "matched_seq_count": int(value.get("matched_seq_count", 0)),
            "consecutive_seq_count": int(value.get("consecutive_seq_count", 0)),
            "last_seq": int(value.get("last_seq", 0)),
            "last_recovered_ns": int(value.get("last_recovered_ns", 0)),
            "baseline_ifindex": int(value.get("baseline_ifindex", 0)),
        }
    raw = raw_to_bytes(entry.get("value"))
    if len(raw) < 56:
        raise ValueError(f"recovery value too short: {len(raw)}")
    fields = [int.from_bytes(raw[idx : idx + 8], "little") for idx in range(0, 56, 8)]
    return {
        "first_recovered_ns": fields[0],
        "stable_recovered_ns": fields[1],
        "matched_seq_count": fields[2],
        "consecutive_seq_count": fields[3],
        "last_seq": fields[4],
        "last_recovered_ns": fields[5],
        "baseline_ifindex": fields[6],
    }


def read_flowset(flowset_path: Path):
    rows = []
    if not flowset_path.exists():
        return rows
    lines = flowset_path.read_text(encoding="utf-8").splitlines()
    if not lines:
        return rows
    header = lines[0].split(",")
    for raw in lines[1:]:
        if not raw.strip():
            continue
        rows.append(dict(zip(header, raw.split(","))))
    return rows


def ns_to_ms(trigger_start_ns: int, value_ns: int) -> float | None:
    if not trigger_start_ns or not value_ns or value_ns < trigger_start_ns:
        return None
    return (value_ns - trigger_start_ns) / 1_000_000.0


def format_ms(value_ms: float | None) -> str:
    if value_ms is None:
        return "NA"
    return f"{value_ms:.6f}"


def main():
    parser = argparse.ArgumentParser(description="Format canary recovery summary from BPF map.")
    parser.add_argument("--outdir", required=True)
    parser.add_argument("--run-label", default="run_001")
    args = parser.parse_args()

    outdir = Path(args.outdir)
    trigger_times = json.loads((outdir / "trigger_times.json").read_text(encoding="utf-8"))
    trigger_start_ns = int(trigger_times.get("trigger_start_ns", 0))
    flow_rows = read_flowset(outdir / "flowset.csv")

    recovery_map_path = outdir / "canary_trace_recovery_summary_map.json"
    payload = []
    if recovery_map_path.exists():
        payload = json.loads(recovery_map_path.read_text(encoding="utf-8"))
        if isinstance(payload, dict):
            payload = [payload]

    recovery_by_flow = {}
    for entry in payload:
        flow_key = parse_flow_key(entry)
        recovery_by_flow[flow_key] = parse_recovery_value(entry)

    summary_rows = []
    text_lines = []
    for row in flow_rows:
        flow_key = (
            row.get("src_ip", ""),
            row.get("dst_ip", ""),
            int(row.get("src_port", "0") or 0),
            int(row.get("dst_port", "0") or 0),
        )
        if flow_key not in recovery_by_flow:
            continue
        recovery = recovery_by_flow[flow_key]
        first_ms = ns_to_ms(trigger_start_ns, recovery["first_recovered_ns"])
        stable_ms = ns_to_ms(trigger_start_ns, recovery["stable_recovered_ns"])
        summary_rows.append(
            {
                "flow_id": row.get("flow_id", "unknown"),
                "run_label": args.run_label,
                "first_recovered_ms": first_ms,
                "stable_recovered_ms": stable_ms,
                "matched_seq_count": recovery["matched_seq_count"],
                "consecutive_seq_count": recovery["consecutive_seq_count"],
                "last_seq": recovery["last_seq"],
                "baseline_ifindex": recovery["baseline_ifindex"],
            }
        )
        text_lines.append(row.get("flow_id", "unknown"))
        text_lines.append(
            f"- {args.run_label} : {format_ms(first_ms)} / {format_ms(stable_ms)} ms"
        )

    result = {
        "available": bool(summary_rows),
        "trigger_start_ns": trigger_start_ns,
        "rows": summary_rows,
    }
    (outdir / "path_recovery_summary.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    (outdir / "path_recovery_summary.txt").write_text("\n".join(text_lines) + ("\n" if text_lines else ""), encoding="utf-8")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
