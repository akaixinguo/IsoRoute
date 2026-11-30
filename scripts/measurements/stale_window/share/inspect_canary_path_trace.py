#!/usr/bin/env python3

from __future__ import annotations

import argparse
import json
import socket
from collections import Counter, defaultdict
from pathlib import Path


def raw_to_bytes(raw):
    if isinstance(raw, list):
        return bytes(int(item, 16) if isinstance(item, str) else int(item) for item in raw)
    if isinstance(raw, int):
        return raw.to_bytes((raw.bit_length() + 7) // 8 or 1, "little")
    raise ValueError(f"unsupported raw payload: {raw!r}")


def parse_key(raw_key):
    data = raw_to_bytes(raw_key)
    if len(data) >= 28:
        src_ip = socket.inet_ntoa(data[0:4])
        dst_ip = socket.inet_ntoa(data[4:8])
        src_port = int.from_bytes(data[8:10], "little")
        dst_port = int.from_bytes(data[10:12], "little")
        seq = int.from_bytes(data[12:16], "little")
        ifindex = int.from_bytes(data[16:20], "little")
        mac = ":".join(f"{byte:02x}" for byte in data[20:26])
        return {
            "src_ip": src_ip,
            "dst_ip": dst_ip,
            "src_port": src_port,
            "dst_port": dst_port,
            "seq": seq,
            "ifindex": ifindex,
            "mac": mac,
        }
    if len(data) < 16:
        raise ValueError(f"trace key too short: {len(data)}")
    return {
        "src_ip": "",
        "dst_ip": "",
        "src_port": 0,
        "dst_port": 0,
        "seq": int.from_bytes(data[0:4], "little"),
        "ifindex": int.from_bytes(data[4:8], "little"),
        "mac": ":".join(f"{byte:02x}" for byte in data[8:14]),
    }


def parse_value(entry):
    formatted = entry.get("formatted", {})
    if isinstance(formatted, dict) and isinstance(formatted.get("value"), dict):
        value = formatted["value"]
        return {
            "packets": int(value.get("packets", 0)),
            "first_ns": int(value.get("first_ns", 0)),
            "last_ns": int(value.get("last_ns", 0)),
        }
    raw_value = raw_to_bytes(entry.get("value"))
    if len(raw_value) < 24:
        raise ValueError(f"trace value too short: {len(raw_value)}")
    return {
        "packets": int.from_bytes(raw_value[0:8], "little"),
        "first_ns": int.from_bytes(raw_value[8:16], "little"),
        "last_ns": int.from_bytes(raw_value[16:24], "little"),
    }


def read_targets(tsv_path: Path):
    targets = {}
    ifindex_targets = defaultdict(list)
    if not tsv_path.exists():
        return targets, {}
    for raw in tsv_path.read_text(encoding="utf-8").splitlines():
        if not raw.strip():
            continue
        node, pid, ifindex, ifname, mac = raw.split("\t")
        target = {
            "node": node,
            "pid": int(pid),
            "ifname": ifname,
            "mac": mac.lower(),
            "ifindex": int(ifindex),
        }
        targets[(mac.lower(), int(ifindex))] = target
        ifindex_targets[int(ifindex)].append(target)
    return targets, ifindex_targets


def read_flowset(flowset_path: Path):
    mapping = {}
    if not flowset_path.exists():
        return mapping
    lines = flowset_path.read_text(encoding="utf-8").splitlines()
    if not lines:
        return mapping
    header = lines[0].split(",")
    for raw in lines[1:]:
        if not raw.strip():
            continue
        parts = raw.split(",")
        row = dict(zip(header, parts))
        key = (
            row.get("src_ip", ""),
            row.get("dst_ip", ""),
            int(row.get("src_port", "0") or 0),
            int(row.get("dst_port", "0") or 0),
        )
        mapping[key] = row
    return mapping


def path_rows(counter: Counter):
    rows = []
    for path, count in counter.most_common():
        rows.append({"path": list(path), "seq_count": count})
    return rows


def main():
    parser = argparse.ArgumentParser(description="Inspect canary path trace events.")
    parser.add_argument("--outdir", required=True)
    args = parser.parse_args()

    outdir = Path(args.outdir)
    trace_map_path = outdir / "canary_trace_map.json"
    targets_path = outdir / "trace_targets.tsv"
    trigger_path = outdir / "trigger_times.json"
    flowset_path = outdir / "flowset.csv"

    if not trace_map_path.exists() or not targets_path.exists():
        summary = {
            "available": False,
            "reason": "trace map or targets metadata missing",
        }
        (outdir / "path_trace_summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
        print(json.dumps(summary, indent=2))
        return

    targets, ifindex_targets = read_targets(targets_path)
    flowset = read_flowset(flowset_path)
    payload = json.loads(trace_map_path.read_text(encoding="utf-8"))
    if isinstance(payload, dict):
        payload = [payload]
    trigger_start_ns = None
    if trigger_path.exists():
        trigger_start_ns = json.loads(trigger_path.read_text(encoding="utf-8")).get("trigger_start_ns")

    events = []
    per_flow_seq = defaultdict(list)
    for entry in payload:
        parsed_key = parse_key(entry.get("key"))
        value = parse_value(entry)
        ifindex = parsed_key["ifindex"]
        mac = parsed_key["mac"]
        target = targets.get((mac.lower(), ifindex), {})
        if not target:
            matches = ifindex_targets.get(ifindex, [])
            if len(matches) == 1:
                target = matches[0]
        flow_key = (
            parsed_key["src_ip"],
            parsed_key["dst_ip"],
            parsed_key["src_port"],
            parsed_key["dst_port"],
        )
        flow_row = flowset.get(flow_key, {})
        flow_id = flow_row.get("flow_id") or (
            f'{parsed_key["src_ip"]}:{parsed_key["src_port"]}->{parsed_key["dst_ip"]}:{parsed_key["dst_port"]}'
            if parsed_key["src_ip"]
            else "unknown"
        )
        event = {
            "flow_id": flow_id,
            "src_ip": parsed_key["src_ip"],
            "dst_ip": parsed_key["dst_ip"],
            "src_port": parsed_key["src_port"],
            "dst_port": parsed_key["dst_port"],
            "seq": parsed_key["seq"],
            "node": target.get("node", "unknown"),
            "pid": target.get("pid"),
            "ifname": target.get("ifname", f"ifindex-{ifindex}"),
            "ifindex": ifindex,
            "mac": mac.lower(),
            "packets": value["packets"],
            "first_ns": value["first_ns"],
            "last_ns": value["last_ns"],
            "phase": (
                "prefault"
                if trigger_start_ns is not None and value["first_ns"] < trigger_start_ns
                else "postfault"
            ),
        }
        events.append(event)
        per_flow_seq[(flow_id, parsed_key["seq"])].append(event)

    events.sort(key=lambda item: (item["flow_id"], item["seq"], item["first_ns"], item["ifindex"]))
    with (outdir / "path_trace_events.jsonl").open("w", encoding="utf-8") as fh:
        for event in events:
            fh.write(json.dumps(event, sort_keys=True) + "\n")

    per_flow_prefault = defaultdict(Counter)
    per_flow_postfault = defaultdict(Counter)
    first_postfault_path = {}
    with (outdir / "path_trace_sequences.jsonl").open("w", encoding="utf-8") as fh:
        for flow_id, seq in sorted(per_flow_seq):
            hops = sorted(per_flow_seq[(flow_id, seq)], key=lambda item: (item["first_ns"], item["ifindex"]))
            hop_labels = [f'{hop["node"]}:{hop["ifname"]}' for hop in hops]
            phase = "prefault" if hops[0]["phase"] == "prefault" else "postfault"
            row = {
                "flow_id": flow_id,
                "seq": seq,
                "phase": phase,
                "hops": hop_labels,
                "first_ns": hops[0]["first_ns"],
                "last_ns": hops[-1]["last_ns"],
            }
            fh.write(json.dumps(row, sort_keys=True) + "\n")
            if phase == "prefault":
                per_flow_prefault[flow_id][tuple(hop_labels)] += 1
            else:
                per_flow_postfault[flow_id][tuple(hop_labels)] += 1
                if flow_id not in first_postfault_path:
                    first_postfault_path[flow_id] = hop_labels

    flow_summaries = []
    for flow_id in sorted({*per_flow_prefault.keys(), *per_flow_postfault.keys()}):
        prefault_paths = per_flow_prefault[flow_id]
        postfault_paths = per_flow_postfault[flow_id]
        flow_summaries.append(
            {
                "flow_id": flow_id,
                "dominant_prefault_path": list(prefault_paths.most_common(1)[0][0]) if prefault_paths else [],
                "dominant_postfault_path": list(postfault_paths.most_common(1)[0][0]) if postfault_paths else [],
                "first_postfault_path": first_postfault_path.get(flow_id, []),
                "prefault_paths": path_rows(prefault_paths),
                "postfault_paths": path_rows(postfault_paths),
                "sequence_count": sum(prefault_paths.values()) + sum(postfault_paths.values()),
            }
        )

    summary = {
        "available": True,
        "trigger_start_ns": trigger_start_ns,
        "event_count": len(events),
        "sequence_count": len(per_flow_seq),
        "flow_count": len(flow_summaries),
        "flow_summaries": flow_summaries,
    }
    if len(flow_summaries) == 1:
        only = flow_summaries[0]
        summary.update(
            {
                "dominant_prefault_path": only["dominant_prefault_path"],
                "dominant_postfault_path": only["dominant_postfault_path"],
                "first_postfault_path": only["first_postfault_path"],
                "prefault_paths": only["prefault_paths"],
                "postfault_paths": only["postfault_paths"],
            }
        )
    (outdir / "path_trace_summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
