#!/usr/bin/env python3

import argparse
import csv
import json
import subprocess
import urllib.request
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
SHARE_DIR = SCRIPT_DIR.parent / "share"
sys.path.insert(0, str(SHARE_DIR))

from inspect_udp_receiver_recovery import (  # type: ignore
    build_disruption_metrics,
    build_fixed_window_loss,
    find_recovery_window,
    infer_gap_threshold_ns,
    read_receiver_rows,
)


def fetch_json(url: str):
    with urllib.request.urlopen(url, timeout=5) as resp:
        return json.load(resp)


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


def load_json_stream(text: str):
    decoder = json.JSONDecoder()
    pos = 0
    values = []
    while pos < len(text):
        while pos < len(text) and text[pos].isspace():
            pos += 1
        if pos >= len(text):
            break
        value, pos = decoder.raw_decode(text, pos)
        values.append(value)
    if len(values) == 1:
        return values[0]
    merged = []
    for value in values:
        if isinstance(value, list):
            merged.extend(value)
        else:
            merged.append(value)
    return merged


def lookup_map(path: str, key: int):
    cmd = ["bpftool", "-j", "map", "dump", "pinned", path]
    out = subprocess.check_output(cmd, text=True)
    payload = load_json_stream(out)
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


def ratio_pct(part, total):
    if part is None or total is None or total == 0:
        return None
    return part * 100.0 / total


def read_optional_json(path: Path):
    if not path.exists():
        return None
    return json.loads(path.read_text(encoding="utf-8"))


def load_rib_summary(path: Path):
    payload = read_optional_json(path)
    if not isinstance(payload, dict):
        return None
    return payload


# #region debug-point E:final-summary
def report_debug_event(hypothesis_id: str, message: str, data: dict[str, object]):
    url = "http://127.0.0.1:7777/event"
    session_id = "fibypass-lr-regression"
    try:
        with open(".dbg/fibypass-lr-regression.env", "r", encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("DEBUG_SERVER_URL="):
                    url = line.split("=", 1)[1].strip()
                elif line.startswith("DEBUG_SESSION_ID="):
                    session_id = line.split("=", 1)[1].strip()
    except Exception:
        pass
    payload = {
        "sessionId": session_id,
        "runId": "pre-fix",
        "hypothesisId": hypothesis_id,
        "location": "inspect_canary_measurement.py",
        "msg": message,
        "data": data,
    }
    try:
        urllib.request.urlopen(
            urllib.request.Request(
                url,
                data=json.dumps(payload).encode(),
                headers={"Content-Type": "application/json"},
            ),
            timeout=1,
        ).read()
    except Exception:
        pass
# #endregion


def build_receiver_recovery(
    outdir: Path,
    trigger_start_ns: int | None,
    stable_n: int,
    min_gap_ms: float,
    gap_factor: float,
    canary_config: dict | None,
):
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
            "first_gap_prev_seq": None,
            "first_gap_cur_seq": None,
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
                "trigger_to_recovered_first_estimate_ms": None,
                "trigger_to_recovered_stable_estimate_ms": None,
                "trigger_to_recovered_first_ms": None,
                "trigger_to_recovered_stable_ms": None,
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
        "first_gap_prev_seq": recovery["first_gap_prev_seq"],
        "first_gap_cur_seq": recovery["first_gap_cur_seq"],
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
        },
    }


def main():
    parser = argparse.ArgumentParser(description="Collect canary CP/DP measurement results.")
    parser.add_argument("--admin-url", default="http://127.0.0.1:2621")
    parser.add_argument("--pin-path", default="/sys/fs/bpf/fpm_canary")
    parser.add_argument("--outdir", required=True)
    parser.add_argument("--receiver-stable-n", type=int, default=5)
    parser.add_argument("--receiver-min-gap-ms", type=float, default=1.0)
    parser.add_argument("--receiver-gap-factor", type=float, default=3.0)
    args = parser.parse_args()

    outdir = Path(args.outdir)
    outdir.mkdir(parents=True, exist_ok=True)

    canary = fetch_json(f"{args.admin_url}/admin/canary")
    old_stats = lookup_map(f"{args.pin_path}/canary_stats_map", 0)
    recovered_stats = lookup_map(f"{args.pin_path}/canary_stats_map", 1)
    runtime = lookup_map(f"{args.pin_path}/canary_runtime_map", 0)
    trigger_start = read_optional_json(outdir / "trigger_times.json")
    trigger_end = read_optional_json(outdir / "trigger_end.json")
    prefault_route = read_optional_json(outdir / "prefault_route_check.json")
    prefault_packet = read_optional_json(outdir / "prefault_packet_check.json")
    rib_poll = load_rib_summary(outdir / "rib_poll_summary.json")
    profile_snapshot = read_optional_json(outdir / "profile_snapshot.json")
    canary_config = read_optional_json(outdir / "udp_canary_config.json")

    trigger_start_ns = trigger_start.get("trigger_start_ns") if trigger_start else None
    trigger_end_ns = trigger_end.get("trigger_end_ns") if trigger_end else None
    t_cp_ns = canary.get("receive_first_ns") or None
    t_cp_after_trigger_ns = canary.get("receive_after_trigger_first_ns") or None
    handle_start_after_trigger_ns = canary.get("handle_start_after_trigger_first_ns") or None
    handle_done_after_trigger_ns = canary.get("handle_done_after_trigger_first_ns") or None
    t_rib_loss_ns = rib_poll.get("first_no_route_ns") if rib_poll else None
    t_rib_ns = rib_poll.get("first_route_after_gap_ns") if rib_poll else None
    t_rib_any_ns = None
    if rib_poll:
        # Prefer the first observation that explicitly selects the expected failover
        # interface. "Any non-old" can be an intermediate choice and skews the
        # post-RIB dataplane breakdown.
        t_rib_any_ns = rib_poll.get("first_new_selected_ns") or rib_poll.get("first_any_non_old_selected_ns")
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
    receiver_recovery = build_receiver_recovery(
        outdir,
        trigger_start_ns,
        args.receiver_stable_n,
        args.receiver_min_gap_ms,
        args.receiver_gap_factor,
        canary_config,
    )
    primary_metric_source = "receiver"
    primary_first_ns = receiver_recovery.get("first_recovered_ns")
    primary_stable_ns = receiver_recovery.get("stable_recovered_ns")
    primary_last_prefault_ns = receiver_recovery.get("last_prefault_ns")
    trigger_to_recovered_first_ms = receiver_recovery["metrics_ms"]["trigger_to_recovered_first_ms"]
    trigger_to_recovered_stable_ms = receiver_recovery["metrics_ms"]["trigger_to_recovered_stable_ms"]

    trigger_to_t_rib_any_route_ms = (
        ns_to_ms(t_rib_any_ns - trigger_start_ns)
        if trigger_start_ns and t_rib_any_ns
        else None
    )
    t_rib_any_to_dp_first_ms = (
        ns_to_ms(primary_first_ns - t_rib_any_ns)
        if t_rib_any_ns and primary_first_ns
        else None
    )
    t_rib_any_to_dp_stable_ms = (
        ns_to_ms(primary_stable_ns - t_rib_any_ns)
        if t_rib_any_ns and primary_stable_ns
        else None
    )

    summary = {
        "canary": canary,
        "old_path": old_stats,
        "recovered_path": recovered_stats,
        "runtime": runtime,
        "prefault_route_check": prefault_route,
        "prefault_packet_check": prefault_packet,
        "rib_poll": rib_poll,
        "profiles": profile_snapshot,
        "udp_canary_config": canary_config,
        "receiver_recovery": receiver_recovery,
        "metric_source": primary_metric_source,
        "trigger": {
            "trigger_start_ns": trigger_start_ns,
            "trigger_end_ns": trigger_end_ns,
        },
        "t_cp": {
            "definition": "agent_receive_fpm_update_first_ns",
            "source_field": "receive_first_ns",
            "value_ns": t_cp_ns,
        },
        "t_rib": {
            "definition": "zebra_first_selected_route_seen_after_observed_no_route_gap_via_vtysh_polling",
            "source_field": "rib_poll_summary.first_route_after_gap_ns",
            "value_ns": t_rib_ns,
        },
        "t_rib_loss": {
            "definition": "zebra_first_no_route_seen_via_vtysh_polling",
            "source_field": "rib_poll_summary.first_no_route_ns",
            "value_ns": t_rib_loss_ns,
        },
        "t_fpm_after_trigger": {
            "definition": "agent_first_canary_receive_after_trigger_start_ns",
            "source_field": "canary.receive_after_trigger_first_ns",
            "value_ns": t_cp_after_trigger_ns,
        },
        "metrics_ms": {
            "blackhole_first_ms": receiver_recovery["metrics_ms"]["blackhole_first_ms"],
            "blackhole_stable_ms": receiver_recovery["metrics_ms"]["blackhole_stable_ms"],
            "old_last_to_recovered_first_ms": receiver_recovery["metrics_ms"]["old_last_to_recovered_first_ms"],
            "old_last_to_recovered_stable_ms": receiver_recovery["metrics_ms"]["old_last_to_recovered_stable_ms"],
            "trigger_to_old_last_ms": ns_to_ms(old_stats.get("last_ns", 0) - trigger_start_ns)
            if trigger_start_ns and old_stats.get("last_ns")
            else None,
            "trigger_to_recovered_first_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_first_ms"],
            "trigger_to_recovered_stable_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_stable_ms"],
            "trigger_to_recovered_first_estimate_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_first_estimate_ms"],
            "trigger_to_recovered_stable_estimate_ms": receiver_recovery["metrics_ms"]["trigger_to_recovered_stable_estimate_ms"],
            "trigger_window_ms": ns_to_ms(trigger_end_ns - trigger_start_ns)
            if trigger_start_ns and trigger_end_ns
            else None,
            "trigger_to_t_rib_ms": ns_to_ms(t_rib_ns - trigger_start_ns)
            if trigger_start_ns and t_rib_ns
            else None,
            "t_rib_loss_to_t_rib_ms": ns_to_ms(t_rib_ns - t_rib_loss_ns)
            if t_rib_loss_ns and t_rib_ns
            else None,
            "trigger_to_t_rib_any_route_ms": trigger_to_t_rib_any_route_ms,
            "t_rib_any_to_dp_first_ms": t_rib_any_to_dp_first_ms,
            "t_rib_any_to_dp_stable_ms": t_rib_any_to_dp_stable_ms,
            "frr_zebra_share_to_dp_first_pct": ratio_pct(trigger_to_t_rib_any_route_ms, trigger_to_recovered_first_ms),
            "post_rib_to_dp_first_share_pct": ratio_pct(t_rib_any_to_dp_first_ms, trigger_to_recovered_first_ms),
            "frr_zebra_share_to_dp_stable_pct": ratio_pct(trigger_to_t_rib_any_route_ms, trigger_to_recovered_stable_ms),
            "post_rib_to_dp_stable_share_pct": ratio_pct(t_rib_any_to_dp_stable_ms, trigger_to_recovered_stable_ms),
            "t_rib_to_dp_first_ms": ns_to_ms(primary_first_ns - t_rib_ns)
            if t_rib_ns and primary_first_ns
            else None,
            "t_rib_to_dp_stable_ms": ns_to_ms(primary_stable_ns - t_rib_ns)
            if t_rib_ns and primary_stable_ns
            else None,
            "t_cp_to_handle_start_ms": ns_to_ms(canary["handle_start_first_ns"] - t_cp_ns)
            if t_cp_ns and canary.get("handle_start_first_ns")
            else None,
            "t_cp_to_handle_done_ms": ns_to_ms(canary["handle_done_first_ns"] - t_cp_ns)
            if t_cp_ns and canary.get("handle_done_first_ns")
            else None,
            "t_cp_to_dp_first_ms": ns_to_ms(primary_first_ns - t_cp_ns)
            if t_cp_ns and primary_first_ns
            else None,
            "handle_done_to_dp_first_ms": ns_to_ms(primary_first_ns - canary["handle_done_first_ns"])
            if canary.get("handle_done_first_ns") and primary_first_ns
            else None,
            "t_cp_to_dp_stable_ms": ns_to_ms(primary_stable_ns - t_cp_ns)
            if t_cp_ns and primary_stable_ns
            else None,
            "handle_done_to_dp_stable_ms": ns_to_ms(primary_stable_ns - canary["handle_done_first_ns"])
            if canary.get("handle_done_first_ns") and primary_stable_ns
            else None,
            "trigger_to_fpm_rx_ms": ns_to_ms(t_cp_after_trigger_ns - trigger_start_ns)
            if trigger_start_ns and t_cp_after_trigger_ns
            else None,
            "fpm_rx_to_handle_start_ms": ns_to_ms(handle_start_after_trigger_ns - t_cp_after_trigger_ns)
            if t_cp_after_trigger_ns and handle_start_after_trigger_ns
            else None,
            "fpm_rx_to_handle_done_ms": ns_to_ms(handle_done_after_trigger_ns - t_cp_after_trigger_ns)
            if t_cp_after_trigger_ns and handle_done_after_trigger_ns
            else None,
            "handle_done_after_trigger_to_dp_first_ms": ns_to_ms(primary_first_ns - handle_done_after_trigger_ns)
            if handle_done_after_trigger_ns and primary_first_ns
            else None,
            "handle_done_after_trigger_to_dp_stable_ms": ns_to_ms(primary_stable_ns - handle_done_after_trigger_ns)
            if handle_done_after_trigger_ns and primary_stable_ns
            else None,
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

    report_debug_event(
        "E",
        "[DEBUG] final summary",
        {
            "outdir": str(outdir),
            "metric_source": primary_metric_source,
            "prefault_route_ok": None if prefault_route is None else bool(prefault_route.get("ok")),
            "prefault_packet_ok": None if prefault_packet is None else bool(prefault_packet.get("ok")),
            "blackhole_first_ms": summary["metrics_ms"]["blackhole_first_ms"],
            "blackhole_stable_ms": summary["metrics_ms"]["blackhole_stable_ms"],
            "trigger_to_recovered_first_estimate_ms": summary["metrics_ms"]["trigger_to_recovered_first_estimate_ms"],
            "trigger_to_recovered_stable_estimate_ms": summary["metrics_ms"]["trigger_to_recovered_stable_estimate_ms"],
            "trigger_to_t_rib_any_route_ms": summary["metrics_ms"]["trigger_to_t_rib_any_route_ms"],
            "t_rib_any_to_dp_first_ms": summary["metrics_ms"]["t_rib_any_to_dp_first_ms"],
            "t_cp_to_dp_first_ms": summary["metrics_ms"]["t_cp_to_dp_first_ms"],
            "tc_trigger_to_recovered_first_estimate_ms": summary["tc_metrics_ms"]["trigger_to_recovered_first_ms"],
            "tc_trigger_to_recovered_stable_estimate_ms": summary["tc_metrics_ms"]["trigger_to_recovered_stable_ms"],
        },
    )

    (outdir / "canary_snapshot.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")

    with (outdir / "canary_summary.csv").open("w", newline="", encoding="utf-8") as f:
        writer = csv.writer(f)
        writer.writerow(["metric", "value"])
        writer.writerow(["prefix", canary.get("prefix", "")])
        writer.writerow(["receive_count", canary.get("receive_count", 0)])
        writer.writerow(["handle_count", canary.get("handle_count", 0)])
        writer.writerow(["old_packets", old_stats.get("packets", 0)])
        writer.writerow(["recovered_packets", recovered_stats.get("packets", 0)])
        writer.writerow(["old_last_ns", old_stats.get("last_ns", 0)])
        writer.writerow(["recovered_first_ns", recovered_stats.get("first_ns", 0)])
        writer.writerow(["recovered_last_ns", recovered_stats.get("last_ns", 0)])
        writer.writerow(["stable_ns", runtime.get("stable_ns", 0)])
        writer.writerow(["prefault_route_ok", "" if prefault_route is None else int(bool(prefault_route.get("ok")))])
        writer.writerow(["prefault_packet_ok", "" if prefault_packet is None else int(bool(prefault_packet.get("ok")))])
        writer.writerow(["metric_source", primary_metric_source])
        writer.writerow(["receiver_packets", receiver_recovery.get("receiver_packets", 0)])
        writer.writerow(["receiver_observed_gap", int(bool(receiver_recovery.get("observed_gap")))])
        writer.writerow(["receiver_gap_threshold_ms", "" if receiver_recovery.get("gap_threshold_ms") is None else f"{receiver_recovery['gap_threshold_ms']:.6f}"])
        writer.writerow(["receiver_gap_duration_ms", "" if receiver_recovery.get("gap_duration_ms") is None else f"{receiver_recovery['gap_duration_ms']:.6f}"])
        writer.writerow(["blackhole_first_definition", "last_prefault_packet_to_first_postfault_packet_at_receiver"])
        writer.writerow(["blackhole_stable_definition", "last_prefault_packet_to_stable_postfault_packet_at_receiver"])
        writer.writerow(["trigger_estimate_definition", "trigger_relative_estimate_not_canonical_blackhole_time"])
        writer.writerow(["t_cp_definition", "agent_receive_fpm_update_first_ns"])
        writer.writerow(["t_cp_ns", "" if t_cp_ns is None else t_cp_ns])
        writer.writerow(["t_rib_definition", "zebra_first_selected_route_seen_after_observed_no_route_gap_via_vtysh_polling"])
        writer.writerow(["t_rib_ns", "" if t_rib_ns is None else t_rib_ns])
        writer.writerow(["t_rib_loss_ns", "" if t_rib_loss_ns is None else t_rib_loss_ns])
        writer.writerow(["trigger_start_ns", "" if trigger_start_ns is None else trigger_start_ns])
        writer.writerow(["trigger_end_ns", "" if trigger_end_ns is None else trigger_end_ns])
        for key, value in summary["metrics_ms"].items():
            writer.writerow([key, "" if value is None else f"{value:.6f}"])
        for key, value in summary["tc_metrics_ms"].items():
            writer.writerow([f"tc_{key}", "" if value is None else f"{value:.6f}"])

    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
