#!/usr/bin/env python3

import argparse
import json
import signal
import subprocess
import sys
import time
from pathlib import Path


stop_requested = False


def handle_signal(signum, frame):
    del signum, frame
    global stop_requested
    stop_requested = True


def monotonic_ns() -> int:
    return time.monotonic_ns()


def run_vtysh(pid: int, prefix: str) -> str:
    cmd = [
        "nsenter",
        "-t",
        str(pid),
        "-m",
        "-n",
        "-p",
        "--",
        "vtysh",
        "-c",
        f"show ip route {prefix} json",
    ]
    return subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL)


def extract_selected(payload: dict, prefix: str) -> dict:
    routes = payload.get(prefix, [])
    if not isinstance(routes, list):
        return {}
    for route in routes:
        if not isinstance(route, dict):
            continue
        if not route.get("selected", False):
            continue
        nexthops = route.get("nexthops", [])
        selected_nh = None
        if isinstance(nexthops, list):
            for nh in nexthops:
                if isinstance(nh, dict) and nh.get("active", False):
                    selected_nh = nh
                    break
            if selected_nh is None and nexthops:
                selected_nh = nexthops[0]
        return {
            "protocol": route.get("protocol"),
            "metric": route.get("metric"),
            "distance": route.get("distance"),
            "selected": bool(route.get("selected")),
            "dest_selected": bool(route.get("destSelected")),
            "installed": bool(route.get("installed")),
            "nexthop_ip": None if not isinstance(selected_nh, dict) else selected_nh.get("ip"),
            "interface_name": None if not isinstance(selected_nh, dict) else selected_nh.get("interfaceName"),
            "interface_index": None if not isinstance(selected_nh, dict) else selected_nh.get("interfaceIndex"),
            "nexthop_active": None if not isinstance(selected_nh, dict) else bool(selected_nh.get("active")),
        }
    return {}


def main():
    parser = argparse.ArgumentParser(description="Poll Zebra RIB selected route via vtysh json.")
    parser.add_argument("--pid", required=True, type=int)
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--old-if", required=True)
    parser.add_argument("--new-if", default="")
    parser.add_argument("--poll-interval-ms", type=float, default=20.0)
    parser.add_argument("--outdir", required=True)
    args = parser.parse_args()

    outdir = Path(args.outdir)
    outdir.mkdir(parents=True, exist_ok=True)
    samples_path = outdir / "rib_poll_samples.jsonl"
    summary_path = outdir / "rib_poll_summary.json"

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    first_old_ns = None
    first_any_non_old_ns = None
    first_new_selected_ns = None
    first_no_route_ns = None
    first_route_after_gap_ns = None
    last_selected_ns = None
    last_selected_if = None
    seen_gap = False
    sample_count = 0
    errors = 0

    with samples_path.open("w", encoding="utf-8") as out:
        while not stop_requested:
            now_ns = monotonic_ns()
            record = {
                "sample_ns": now_ns,
                "prefix": args.prefix,
            }
            try:
                raw = run_vtysh(args.pid, args.prefix)
                payload = json.loads(raw)
                selected = extract_selected(payload, args.prefix)
                record["ok"] = True
                record["selected_route"] = selected
                selected_if = selected.get("interface_name")
                if selected_if:
                    last_selected_ns = now_ns
                    last_selected_if = selected_if
                    if selected_if == args.old_if and first_old_ns is None:
                        first_old_ns = now_ns
                    if selected_if != args.old_if and first_any_non_old_ns is None:
                        first_any_non_old_ns = now_ns
                    if args.new_if and selected_if == args.new_if and first_new_selected_ns is None:
                        first_new_selected_ns = now_ns
                    if seen_gap and first_route_after_gap_ns is None:
                        first_route_after_gap_ns = now_ns
                elif first_no_route_ns is None:
                    first_no_route_ns = now_ns
                    seen_gap = True
                elif not seen_gap:
                    seen_gap = True
            except Exception as exc:  # prototype collector: keep polling through transient failures
                errors += 1
                record["ok"] = False
                record["error"] = str(exc)
            out.write(json.dumps(record) + "\n")
            out.flush()
            sample_count += 1
            time.sleep(max(args.poll_interval_ms, 1.0) / 1000.0)

    summary = {
        "prefix": args.prefix,
        "old_if": args.old_if,
        "new_if": args.new_if,
        "poll_interval_ms": args.poll_interval_ms,
        "sample_count": sample_count,
        "errors": errors,
        "first_old_selected_ns": first_old_ns,
        "first_any_non_old_selected_ns": first_any_non_old_ns,
        "first_new_selected_ns": first_new_selected_ns,
        "first_no_route_ns": first_no_route_ns,
        "first_route_after_gap_ns": first_route_after_gap_ns,
        "last_selected_ns": last_selected_ns,
        "last_selected_if": last_selected_if,
    }
    summary_path.write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
