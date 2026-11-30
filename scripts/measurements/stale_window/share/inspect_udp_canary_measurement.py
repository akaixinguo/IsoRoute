#!/usr/bin/env python3

import argparse
import csv
import json
import subprocess
from pathlib import Path

from inspect_udp_receiver_recovery import (
    build_disruption_metrics,
    build_fixed_window_loss,
    find_recovery_window,
    infer_gap_threshold_ns,
    read_receiver_rows,
)


def _key_to_int(raw):
    if isinstance(raw, int):
        return raw
    if isinstance(raw, list):
        total = 0
        for idx, item in enumerate(raw):
            if isinstance(item, str):
                total |= int(item, 16) << (idx * 8)
            else:
                total |= int(item) << (idx * 8)
        return total
    raise ValueError(f"unsupported key format: {raw!r}")


def lookup_map(path: str, key: int):
    cmd = ["bpftool", "-j", "map", "dump", "pinned", path]
    out = subprocess.check_output(cmd, text=True)
    payload = json.loads(out)
    if isinstance(payload, list):
        for entry in payload:
            if _key_to_int(entry.get("key")) == key:
                if "formatted" in entry and isinstance(entry["formatted"], dict):
                    return entry["formatted"].get("value", {})
                return entry.get("value", {})
        return {}
    return payload.get("value", payload)


def ns_to_ms(delta_ns):
    if delta_ns is None:
        return None
    return delta_ns / 1_000_000.0


def read_optional_json(path: Path):
    if not path.exists():
        return None
    return json.loads(path.read_text(encoding="utf-8"))


def build_receiver_recovery(outdir, trigger_start_ns, stable_n, min_gap_ms, gap_factor, canary_config):
    receiver_rows = read_receiver_rows(outdir / "receiver.csv")
    if trigger_start_ns is None:
        return {
            "receiver_packets": len(receiver_rows),
            "observed_gap": False,
            "first_recovered_ns": None,
            "stable_recovered_ns": None,
            "last_prefault_ns": None,
            "gap_threshold_ms": None,
            "gap_duration_ms": None,
            "first_recovered_seq": None,
            "stable_recovered_seq": None,
            "recovery_seq_trace": "",
            "skipped_reorder_gaps": [],
            "fixed_window_loss": None,
            "metrics_ms": {
                "blackhole_first_ms": None,
                "blackhole_stable_ms": None,
                "old_last_to_recovered_first_ms": None,
                "old_last_to_recovered_stable_ms": None,
                "trigger_to_recovered_first_ms": None,
                "trigger_to_recovered_stable_ms": None,
                "trigger_to_recovered_first_estimate_ms": None,
                "trigger_to_recovered_stable_estimate_ms": None,
            },
        }
    gap_threshold_ns = infer_gap_threshold_ns(receiver_rows, trigger_start_ns, min_gap_ms, gap_factor)
    recovery = find_recovery_window(receiver_rows, trigger_start_ns, stable_n, gap_threshold_ns)
    pps = float(canary_config.get("pps", 2000.0) if canary_config else 2000.0)
    fixed_window = build_fixed_window_loss(
        receiver_rows,
        trigger_start_ns,
        pps,
        float(canary_config.get("fixed_window_pre_ms", 200.0) if canary_config else 200.0),
        float(canary_config.get("fixed_window_post_ms", 2000.0) if canary_config else 2000.0),
        float(canary_config.get("fixed_window_sec", 10.0) if canary_config else 10.0),
    )
    disruption_metrics = build_disruption_metrics(receiver_rows, recovery, pps)
    return {
        "receiver_packets": len(receiver_rows),
        "observed_gap": bool(recovery["observed_gap"]),
        "first_recovered_ns": recovery["first_ns"],
        "stable_recovered_ns": recovery["stable_ns"],
        "last_prefault_ns": recovery["last_prefault_ns"],
        "gap_threshold_ms": ns_to_ms(gap_threshold_ns),
        "gap_duration_ms": ns_to_ms(recovery["gap_duration_ns"]),
        "first_recovered_seq": recovery["first_recovered_seq"],
        "stable_recovered_seq": recovery["stable_recovered_seq"],
        "first_lost_seq": recovery["first_lost_seq"],
        "last_lost_seq": recovery["last_lost_seq"],
        "stable_last_lost_seq": recovery["stable_last_lost_seq"],
        "recovery_seq_trace": recovery["recovery_seq_trace"],
        "skipped_reorder_gaps": recovery["skipped_reorder_gaps"],
        "fixed_window_loss": fixed_window,
        "metrics_ms": {
            "blackhole_first_ms": disruption_metrics["blackhole_first_ms"],
            "blackhole_stable_ms": disruption_metrics["blackhole_stable_ms"],
            "old_last_to_recovered_first_ms": disruption_metrics["blackhole_first_ms"],
            "old_last_to_recovered_stable_ms": disruption_metrics["blackhole_stable_ms"],
            "trigger_to_recovered_first_ms": (
                ns_to_ms(int(recovery["first_ns"]) - trigger_start_ns)
                if recovery["first_ns"] is not None
                else None
            ),
            "trigger_to_recovered_stable_ms": (
                ns_to_ms(int(recovery["stable_ns"]) - trigger_start_ns)
                if recovery["stable_ns"] is not None
                else None
            ),
            "trigger_to_recovered_first_estimate_ms": (
                ns_to_ms(int(recovery["first_ns"]) - trigger_start_ns)
                if recovery["first_ns"] is not None
                else None
            ),
            "trigger_to_recovered_stable_estimate_ms": (
                ns_to_ms(int(recovery["stable_ns"]) - trigger_start_ns)
                if recovery["stable_ns"] is not None
                else None
            ),
        },
    }


def main():
    parser = argparse.ArgumentParser(description="Collect shared UDP canary measurement results.")
    parser.add_argument("--pin-path", default="/sys/fs/bpf/fpm_canary")
    parser.add_argument("--outdir", required=True)
    parser.add_argument("--receiver-stable-n", type=int, default=5)
    parser.add_argument("--receiver-min-gap-ms", type=float, default=1.0)
    parser.add_argument("--receiver-gap-factor", type=float, default=3.0)
    args = parser.parse_args()

    outdir = Path(args.outdir)
    outdir.mkdir(parents=True, exist_ok=True)

    old_stats = lookup_map(f"{args.pin_path}/canary_stats_map", 0)
    recovered_stats = lookup_map(f"{args.pin_path}/canary_stats_map", 1)
    runtime = lookup_map(f"{args.pin_path}/canary_runtime_map", 0)
    trigger_start = read_optional_json(outdir / "trigger_times.json")
    trigger_end = read_optional_json(outdir / "trigger_end.json")
    prefault_route = read_optional_json(outdir / "prefault_route_check.json")
    prefault_packet = read_optional_json(outdir / "prefault_packet_check.json")
    canary_config = read_optional_json(outdir / "udp_canary_config.json")

    trigger_start_ns = trigger_start.get("trigger_start_ns") if trigger_start else None
    trigger_end_ns = trigger_end.get("trigger_end_ns") if trigger_end else None

    # Main dataplane metric: receiver-side end-to-end loss/recovery timing.
    # This mirrors fibypass/inspect_canary_measurement.py so both schemes
    # share the exact same blackhole_first_ms / blackhole_stable_ms contract.
    receiver_recovery = build_receiver_recovery(
        outdir,
        trigger_start_ns,
        args.receiver_stable_n,
        args.receiver_min_gap_ms,
        args.receiver_gap_factor,
        canary_config,
    )

    # Source-side tc/BPF timing kept only as an auxiliary cross-check.
    tc_old_last_to_recovered_first_ms = (
        ns_to_ms(recovered_stats.get("first_ns", 0) - old_stats.get("last_ns", 0))
        if old_stats.get("last_ns") and recovered_stats.get("first_ns")
        else None
    )
    tc_old_last_to_recovered_stable_ms = (
        ns_to_ms(runtime.get("stable_ns", 0) - old_stats.get("last_ns", 0))
        if old_stats.get("last_ns") and runtime.get("stable_ns")
        else None
    )
    tc_trigger_to_recovered_first_ms = (
        ns_to_ms(recovered_stats.get("first_ns", 0) - trigger_start_ns)
        if trigger_start_ns and recovered_stats.get("first_ns")
        else None
    )
    tc_trigger_to_recovered_stable_ms = (
        ns_to_ms(runtime.get("stable_ns", 0) - trigger_start_ns)
        if trigger_start_ns and runtime.get("stable_ns")
        else None
    )

    summary = {
        "old_path": old_stats,
        "recovered_path": recovered_stats,
        "runtime": runtime,
        "prefault_route_check": prefault_route,
        "prefault_packet_check": prefault_packet,
        "udp_canary_config": canary_config,
        "receiver_recovery": receiver_recovery,
        "metric_source": "receiver",
        "trigger": {
            "trigger_start_ns": trigger_start_ns,
            "trigger_end_ns": trigger_end_ns,
        },
        "metrics_ms": {
            "blackhole_first_ms": receiver_recovery["metrics_ms"]["blackhole_first_ms"],
            "blackhole_stable_ms": receiver_recovery["metrics_ms"]["blackhole_stable_ms"],
            "old_last_to_recovered_first_ms": receiver_recovery["metrics_ms"]["old_last_to_recovered_first_ms"],
            "old_last_to_recovered_stable_ms": receiver_recovery["metrics_ms"]["old_last_to_recovered_stable_ms"],
            "trigger_to_old_last_ms": (
                ns_to_ms(old_stats.get("last_ns", 0) - trigger_start_ns)
                if trigger_start_ns and old_stats.get("last_ns")
                else None
            ),
            "trigger_to_recovered_first_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_first_ms"],
            "trigger_to_recovered_stable_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_stable_ms"],
            "trigger_to_recovered_first_estimate_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_first_estimate_ms"],
            "trigger_to_recovered_stable_estimate_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_stable_estimate_ms"],
            "trigger_window_ms": (
                ns_to_ms(trigger_end_ns - trigger_start_ns)
                if trigger_start_ns and trigger_end_ns
                else None
            ),
        },
        "tc_metrics_ms": {
            "tc_blackhole_first_ms": tc_old_last_to_recovered_first_ms,
            "tc_blackhole_stable_ms": tc_old_last_to_recovered_stable_ms,
            "old_last_to_recovered_first_ms": tc_old_last_to_recovered_first_ms,
            "old_last_to_recovered_stable_ms": tc_old_last_to_recovered_stable_ms,
            "trigger_to_recovered_first_ms": tc_trigger_to_recovered_first_ms,
            "trigger_to_recovered_stable_ms": tc_trigger_to_recovered_stable_ms,
            "trigger_to_recovered_first_estimate_ms": tc_trigger_to_recovered_first_ms,
            "trigger_to_recovered_stable_estimate_ms": tc_trigger_to_recovered_stable_ms,
        },
    }

    (outdir / "udp_canary_snapshot.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")

    with (outdir / "udp_canary_summary.csv").open("w", newline="", encoding="utf-8") as f:
        writer = csv.writer(f)
        writer.writerow(["metric", "value"])
        writer.writerow(["old_packets", old_stats.get("packets", 0)])
        writer.writerow(["recovered_packets", recovered_stats.get("packets", 0)])
        writer.writerow(["old_first_ns", old_stats.get("first_ns", 0)])
        writer.writerow(["old_last_ns", old_stats.get("last_ns", 0)])
        writer.writerow(["recovered_first_ns", recovered_stats.get("first_ns", 0)])
        writer.writerow(["recovered_last_ns", recovered_stats.get("last_ns", 0)])
        writer.writerow(["stable_ns", runtime.get("stable_ns", 0)])
        writer.writerow(["prefault_route_ok", "" if prefault_route is None else int(bool(prefault_route.get("ok")))])
        writer.writerow(["prefault_packet_ok", "" if prefault_packet is None else int(bool(prefault_packet.get("ok")))])
        writer.writerow(["metric_source", "receiver"])
        writer.writerow(["receiver_packets", receiver_recovery.get("receiver_packets", 0)])
        writer.writerow(["receiver_observed_gap", int(bool(receiver_recovery.get("observed_gap")))])
        writer.writerow(["receiver_gap_threshold_ms", "" if receiver_recovery.get("gap_threshold_ms") is None else f"{receiver_recovery['gap_threshold_ms']:.6f}"])
        writer.writerow(["receiver_gap_duration_ms", "" if receiver_recovery.get("gap_duration_ms") is None else f"{receiver_recovery['gap_duration_ms']:.6f}"])
        writer.writerow(["blackhole_first_definition", "last_prefault_packet_to_first_postfault_packet_at_receiver"])
        writer.writerow(["blackhole_stable_definition", "last_prefault_packet_to_stable_postfault_packet_at_receiver"])
        writer.writerow(["trigger_estimate_definition", "trigger_relative_estimate_not_canonical_blackhole_time"])
        writer.writerow(["trigger_start_ns", "" if trigger_start_ns is None else trigger_start_ns])
        writer.writerow(["trigger_end_ns", "" if trigger_end_ns is None else trigger_end_ns])
        for key, value in summary["metrics_ms"].items():
            writer.writerow([key, "" if value is None else f"{value:.6f}"])
        for key, value in summary["tc_metrics_ms"].items():
            writer.writerow([f"tc_{key}", "" if value is None else f"{value:.6f}"])

    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
