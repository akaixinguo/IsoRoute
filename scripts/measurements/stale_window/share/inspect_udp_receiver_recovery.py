#!/usr/bin/env python3

from __future__ import annotations

import argparse
import csv
import json
import statistics
from pathlib import Path


def ns_to_ms(delta_ns: int | None) -> float | None:
    if delta_ns is None:
        return None
    return delta_ns / 1_000_000.0


def read_receiver_rows(path: Path) -> list[dict[str, int]]:
    rows: list[dict[str, int]] = []
    if not path.exists():
        return rows
    with path.open(newline="", encoding="utf-8") as fh:
        for row in csv.DictReader(fh):
            rows.append(
                {
                    "recv_ns": int(row["recv_monotonic_ns"]),
                    "seq": int(row["seq"]),
                    "send_ns": int(row["send_monotonic_ns"]) if row.get("send_monotonic_ns") else 0,
                }
            )
    rows.sort(key=lambda item: item["recv_ns"])
    return rows


def format_seq_span(start_seq: int, end_seq: int) -> str:
    if start_seq == end_seq:
        return str(start_seq)
    if end_seq == start_seq + 1:
        return f"{start_seq},{end_seq}"
    return f"{start_seq}..{end_seq}"


def build_recovery_seq_trace(
    skipped_reorder_gaps: list[dict[str, object]],
    real_gap_prev_seq: int | None,
    real_gap_cur_seq: int | None,
    real_first_lost_seq: int | None,
    real_last_lost_seq: int | None,
    stable_seq: int | None,
) -> str:
    parts: list[str] = []
    for gap in skipped_reorder_gaps:
        seen_missing = sorted(set(gap.get("early_missing", []) + gap.get("late_missing", [])))
        if seen_missing:
            parts.append(
                f"{gap['prev_seq']}->{gap['cur_seq']}(faked;seen:{format_seq_span(seen_missing[0], seen_missing[-1])})"
            )
        else:
            parts.append(f"{gap['prev_seq']}->{gap['cur_seq']}(faked)")
    if real_gap_prev_seq is not None and real_gap_cur_seq is not None:
        real_part = f"{real_gap_prev_seq}->{real_gap_cur_seq}(real)"
        if real_first_lost_seq is not None and real_last_lost_seq is not None:
            real_part += f";missing={format_seq_span(real_first_lost_seq, real_last_lost_seq)}"
        if stable_seq is not None:
            real_part += f";stable@{stable_seq}"
        parts.append(real_part)
    return " | ".join(parts)


def infer_send_schedule(
    rows: list[dict[str, int]],
    pps: float,
    start_seq: int = 1,
) -> tuple[int | None, int | None]:
    if pps <= 0:
        return None, None
    interval_ns = int(round(1_000_000_000.0 / pps))
    if interval_ns <= 0:
        return None, None
    anchors = [
        row["send_ns"] - (row["seq"] - start_seq) * interval_ns
        for row in rows
        if row.get("send_ns", 0) > 0
    ]
    if not anchors:
        return None, interval_ns
    return int(statistics.median(anchors)), interval_ns


def build_fixed_window_loss(
    rows: list[dict[str, int]],
    trigger_start_ns: int,
    pps: float,
    pre_ms: float,
    post_ms: float,
    fixed_window_sec: float | None = None,
) -> dict[str, int | float | str | None]:
    if fixed_window_sec is None:
        fixed_window_sec = 10.0
    fixed_window_ns = max(0, int(round(fixed_window_sec * 1_000_000_000.0)))
    schedule_start_ns, _ = infer_send_schedule(rows, pps)
    use_send_ns = any(row.get("send_ns", 0) > 0 for row in rows)
    if use_send_ns and schedule_start_ns is not None and fixed_window_ns > 0:
        window_key = "send_ns"
        window_start_ns = schedule_start_ns
        window_end_ns = schedule_start_ns + fixed_window_ns
        relative_pre_ms = (
            max(trigger_start_ns - window_start_ns, 0) / 1_000_000.0
            if trigger_start_ns is not None
            else 0.0
        )
        relative_post_ms = (
            max(window_end_ns - trigger_start_ns, 0) / 1_000_000.0
            if trigger_start_ns is not None
            else fixed_window_sec * 1000.0
        )
    else:
        window_key = "send_ns" if use_send_ns else "recv_ns"
        window_start_ns = trigger_start_ns - int(pre_ms * 1_000_000.0)
        window_end_ns = trigger_start_ns + int(post_ms * 1_000_000.0)
        relative_pre_ms = pre_ms
        relative_post_ms = post_ms
    planned_packets = max(0, int(round((window_end_ns - window_start_ns) * pps / 1_000_000_000.0)))
    received_unique = {
        row["seq"]
        for row in rows
        if window_start_ns <= row[window_key] < window_end_ns
    }
    received_packets = len(received_unique)
    loss_packets = max(planned_packets - received_packets, 0)
    return {
        "window_source": window_key,
        "window_start_ns": window_start_ns,
        "window_end_ns": window_end_ns,
        "pre_ms": relative_pre_ms,
        "post_ms": relative_post_ms,
        "window_sec": fixed_window_sec,
        "pps": pps,
        "planned_packets": planned_packets,
        "received_packets": received_packets,
        "loss_packets": loss_packets,
        "loss_rate_pct": (loss_packets * 100.0 / planned_packets) if planned_packets > 0 else None,
    }


def infer_gap_threshold_ns(rows: list[dict[str, int]], trigger_start_ns: int, min_gap_ms: float, gap_factor: float) -> int:
    """Kept for backward-compatible reporting only (gap_threshold_ms in output).

    The recovery decision itself no longer uses this timing threshold; see
    find_recovery_window. A pure inter-arrival-time threshold cannot tell
    apart "one packet delayed by scheduling/docker jitter, but sequence
    still contiguous" from "packets actually lost", and prefault-phase
    jitter regularly exceeds any threshold small enough to catch fast
    real recoveries.
    """
    prefault_rows = [row for row in rows if row["recv_ns"] < trigger_start_ns]
    if len(prefault_rows) < 2:
        return int(min_gap_ms * 1_000_000.0)
    gaps_ns = [
        prefault_rows[idx]["recv_ns"] - prefault_rows[idx - 1]["recv_ns"]
        for idx in range(1, len(prefault_rows))
    ]
    baseline_ns = int(statistics.median(gaps_ns[-200:]))
    return max(int(min_gap_ms * 1_000_000.0), int(baseline_ns * gap_factor))


def find_recovery_window(
    rows: list[dict[str, int]],
    trigger_start_ns: int,
    stable_n: int,
    gap_threshold_ns: int,
) -> dict[str, int | bool | None | str | list[dict[str, object]]]:
    """Detect the post-trigger blackhole window using sequence-number loss.

    The canonical dataplane blackhole is defined by actually lost packets
    (a seq-number jump), not by inter-arrival latency alone. A packet that
    arrives late but in order (seq contiguous) is scheduling/dispatch
    jitter, not a routing blackhole, and must not be reported as one.

    - first_ns: timestamp of the first packet received after the first
      post-trigger seq gap (i.e. the first successfully delivered packet
      following real loss).
    - stable_ns: timestamp where `stable_n` consecutive packets arrive
      with no further seq gaps.
    - gap_threshold_ns is retained only as an informational field in the
      returned/report layer; it does not gate the recovery decision here.
    """
    if len(rows) < 2:
        return {
            "observed_gap": False,
            "first_ns": None,
            "stable_ns": None,
            "last_prefault_ns": rows[-1]["recv_ns"] if rows else None,
            "first_gap_after_trigger_ns": None,
            "first_gap_prev_seq": None,
            "first_gap_cur_seq": None,
            "gap_duration_ns": None,
            "first_recovered_seq": None,
            "stable_recovered_seq": None,
            "first_lost_seq": None,
            "last_lost_seq": None,
            "stable_last_lost_seq": None,
            "skipped_reorder_gaps": [],
            "recovery_seq_trace": "",
        }

    boundary_key = "send_ns" if any(row.get("send_ns", 0) > 0 for row in rows) else "recv_ns"
    last_prefault_row = None
    analysis_rows: list[dict[str, int]] = []
    for row in rows:
        if row.get(boundary_key, 0) < trigger_start_ns:
            last_prefault_row = row
            continue
        analysis_rows.append(row)

    last_prefault_ns = last_prefault_row["recv_ns"] if last_prefault_row is not None else None
    if not analysis_rows:
        return {
            "observed_gap": False,
            "first_ns": None,
            "stable_ns": None,
            "last_prefault_ns": last_prefault_ns,
            "first_gap_after_trigger_ns": None,
            "first_gap_prev_seq": None,
            "first_gap_cur_seq": None,
            "gap_duration_ns": None,
            "first_recovered_seq": None,
            "stable_recovered_seq": None,
            "first_lost_seq": None,
            "last_lost_seq": None,
            "stable_last_lost_seq": None,
            "skipped_reorder_gaps": [],
            "recovery_seq_trace": "",
        }

    seq_to_index = {row["seq"]: idx for idx, row in enumerate(analysis_rows)}

    skipped_reorder_gaps: list[dict[str, object]] = []
    largest_real_gap: dict[str, int] | None = None
    prev = last_prefault_row
    for idx, cur in enumerate(analysis_rows):
        if prev is None:
            prev = cur
            continue
        seq_gap = cur["seq"] - prev["seq"] - 1
        if seq_gap <= 0:
            prev = cur
            continue
        missing = range(prev["seq"] + 1, cur["seq"])
        early_missing = [seq for seq in missing if seq_to_index.get(seq, idx) < idx]
        late_missing = [seq for seq in missing if seq_to_index.get(seq, idx) > idx]
        true_missing = [seq for seq in missing if seq not in seq_to_index]
        if not true_missing:
            # Out-of-order packets routinely show up around the failover boundary.
            # If the "missing" sequence numbers arrive later, this jump is reordering,
            # not a real blackhole, so it must not become the recovery point.
            skipped_reorder_gaps.append(
                {
                    "prev_seq": prev["seq"],
                    "cur_seq": cur["seq"],
                    "early_missing": early_missing,
                    "late_missing": late_missing,
                }
            )
            prev = cur
            continue
        candidate = {
            "idx": idx,
            "prev_seq": prev["seq"],
            "cur_seq": cur["seq"],
            "first_ns": cur["recv_ns"],
            "gap_duration_ns": cur["recv_ns"] - prev["recv_ns"],
              "missing_count": len(true_missing),
              "first_lost_seq": true_missing[0],
              "last_lost_seq": true_missing[-1],
        }
        if (
            largest_real_gap is None
            or candidate["missing_count"] > largest_real_gap["missing_count"]
            or (
                candidate["missing_count"] == largest_real_gap["missing_count"]
                and candidate["first_ns"] < largest_real_gap["first_ns"]
            )
        ):
            largest_real_gap = candidate
        prev = cur

    if largest_real_gap is not None:
        stable_ns = None
        stable_seq = None
        consecutive = 1
        chosen_idx = largest_real_gap["idx"]
        stable_last_real_gap = largest_real_gap
        for jdx in range(chosen_idx + 1, len(analysis_rows)):
            next_gap = analysis_rows[jdx]["seq"] - analysis_rows[jdx - 1]["seq"] - 1
            if next_gap > 0:
                next_missing = range(analysis_rows[jdx - 1]["seq"] + 1, analysis_rows[jdx]["seq"])
                next_true_missing = [seq for seq in next_missing if seq not in seq_to_index]
                if not next_true_missing:
                    consecutive += 1
                    continue
                stable_last_real_gap = {
                    "prev_seq": analysis_rows[jdx - 1]["seq"],
                    "cur_seq": analysis_rows[jdx]["seq"],
                    "first_lost_seq": next_true_missing[0],
                    "last_lost_seq": next_true_missing[-1],
                }
            if next_gap <= 0:
                consecutive += 1
            else:
                consecutive = 1
            if consecutive >= stable_n:
                stable_ns = analysis_rows[jdx]["recv_ns"]
                stable_seq = analysis_rows[jdx]["seq"]
                break
        return {
            "observed_gap": True,
            "first_ns": largest_real_gap["first_ns"],
            "stable_ns": stable_ns,
            "last_prefault_ns": last_prefault_ns,
            "first_gap_after_trigger_ns": largest_real_gap["first_ns"],
            "first_gap_prev_seq": largest_real_gap["prev_seq"],
            "first_gap_cur_seq": largest_real_gap["cur_seq"],
            "gap_duration_ns": largest_real_gap["gap_duration_ns"],
            "first_recovered_seq": largest_real_gap["cur_seq"],
            "stable_recovered_seq": stable_seq,
              "first_lost_seq": largest_real_gap["first_lost_seq"],
              "last_lost_seq": largest_real_gap["last_lost_seq"],
              "stable_last_lost_seq": stable_last_real_gap["last_lost_seq"],
            "skipped_reorder_gaps": skipped_reorder_gaps,
            "recovery_seq_trace": build_recovery_seq_trace(
                skipped_reorder_gaps,
                largest_real_gap["prev_seq"],
                largest_real_gap["cur_seq"],
                  largest_real_gap["first_lost_seq"],
                  largest_real_gap["last_lost_seq"],
                stable_seq,
            ),
        }

    return {
        "observed_gap": False,
        "first_ns": None,
        "stable_ns": None,
        "last_prefault_ns": last_prefault_ns,
        "first_gap_after_trigger_ns": None,
        "first_gap_prev_seq": None,
        "first_gap_cur_seq": None,
        "gap_duration_ns": None,
        "first_recovered_seq": None,
        "stable_recovered_seq": None,
        "first_lost_seq": None,
        "last_lost_seq": None,
        "stable_last_lost_seq": None,
        "skipped_reorder_gaps": skipped_reorder_gaps,
          "recovery_seq_trace": build_recovery_seq_trace(skipped_reorder_gaps, None, None, None, None, None),
    }


def build_disruption_metrics(
    rows: list[dict[str, int]],
    recovery: dict[str, int | bool | None | str | list[dict[str, object]]],
    pps: float,
    start_seq: int = 1,
) -> dict[str, float | int | None]:
    schedule_start_ns, interval_ns = infer_send_schedule(rows, pps, start_seq=start_seq)
    if schedule_start_ns is None or interval_ns is None:
        return {
            "blackhole_first_ms": None,
            "blackhole_stable_ms": None,
            "first_lost_send_ns": None,
            "last_lost_send_ns": None,
            "stable_last_lost_send_ns": None,
        }

    def seq_to_send_ns(seq: int | None) -> int | None:
        if seq is None:
            return None
        return schedule_start_ns + (seq - start_seq) * interval_ns

    first_lost_send_ns = seq_to_send_ns(recovery.get("first_lost_seq"))  # type: ignore[arg-type]
    last_lost_send_ns = seq_to_send_ns(recovery.get("last_lost_seq"))  # type: ignore[arg-type]
    stable_last_lost_send_ns = seq_to_send_ns(recovery.get("stable_last_lost_seq"))  # type: ignore[arg-type]
    return {
        "blackhole_first_ms": (
            ns_to_ms(last_lost_send_ns - first_lost_send_ns)
            if first_lost_send_ns is not None and last_lost_send_ns is not None
            else None
        ),
        "blackhole_stable_ms": (
            ns_to_ms(stable_last_lost_send_ns - first_lost_send_ns)
            if first_lost_send_ns is not None and stable_last_lost_send_ns is not None
            else None
        ),
        "first_lost_send_ns": first_lost_send_ns,
        "last_lost_send_ns": last_lost_send_ns,
        "stable_last_lost_send_ns": stable_last_lost_send_ns,
    }


def main():
    parser = argparse.ArgumentParser(description="Inspect end-to-end UDP receiver recovery timing.")
    parser.add_argument("--run-dir", required=True)
    parser.add_argument("--flow-id", required=True)
    parser.add_argument("--stable-n", type=int, default=5)
    parser.add_argument("--min-gap-ms", type=float, default=50.0)
    parser.add_argument("--gap-factor", type=float, default=20.0)
    parser.add_argument("--fixed-window-pre-ms", type=float, default=200.0)
    parser.add_argument("--fixed-window-post-ms", type=float, default=2000.0)
    parser.add_argument("--pps", type=float, default=2000.0)
    args = parser.parse_args()

    run_dir = Path(args.run_dir)
    trigger_start_ns = json.loads((run_dir / "trigger_times.json").read_text(encoding="utf-8"))["trigger_start_ns"]
    receiver_rows = read_receiver_rows(run_dir / args.flow_id / "receiver.csv")
    gap_threshold_ns = infer_gap_threshold_ns(receiver_rows, trigger_start_ns, args.min_gap_ms, args.gap_factor)
    recovery = find_recovery_window(receiver_rows, trigger_start_ns, args.stable_n, gap_threshold_ns)
    fixed_window = build_fixed_window_loss(
        receiver_rows,
        trigger_start_ns,
        args.pps,
        args.fixed_window_pre_ms,
        args.fixed_window_post_ms,
        fixed_window_sec=10.0,
    )
    disruption_metrics = build_disruption_metrics(receiver_rows, recovery, args.pps)

    result = {
        "flow_id": args.flow_id,
        "trigger_start_ns": trigger_start_ns,
        "stable_n": args.stable_n,
        "gap_threshold_ms": ns_to_ms(gap_threshold_ns),
        "receiver_packets": len(receiver_rows),
        "observed_gap": bool(recovery["observed_gap"]),
        "first_recovered_ns": recovery["first_ns"],
        "stable_recovered_ns": recovery["stable_ns"],
        "last_prefault_ns": recovery["last_prefault_ns"],
        "gap_duration_ms": ns_to_ms(recovery["gap_duration_ns"]),
        "first_gap_prev_seq": recovery["first_gap_prev_seq"],
        "first_gap_cur_seq": recovery["first_gap_cur_seq"],
        "first_recovered_seq": recovery["first_recovered_seq"],
        "stable_recovered_seq": recovery["stable_recovered_seq"],
        "first_lost_seq": recovery["first_lost_seq"],
        "last_lost_seq": recovery["last_lost_seq"],
        "stable_last_lost_seq": recovery["stable_last_lost_seq"],
        "skipped_reorder_gaps": recovery["skipped_reorder_gaps"],
        "recovery_seq_trace": recovery["recovery_seq_trace"],
        "fixed_window_loss": fixed_window,
        "metrics_ms": {
            "blackhole_first_ms": disruption_metrics["blackhole_first_ms"],
            "blackhole_stable_ms": disruption_metrics["blackhole_stable_ms"],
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
        },
    }
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
