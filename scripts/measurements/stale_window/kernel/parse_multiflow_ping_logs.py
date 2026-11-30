#!/usr/bin/env python3
import argparse
import csv
import os
import re
from collections import defaultdict
from dataclasses import dataclass


PING_RE = re.compile(r"^\[(\d+\.\d+)\]\s+(.*)$")
SEQ_RE = re.compile(r"icmp_seq=(\d+)")

PER_FLOW_FIELDNAMES = [
    "flow_id",
    "category",
    "src_node",
    "dst_node",
    "src_ip",
    "dst_ip",
    "blackhole_ms",
    "observed_blackhole_ms",
    "blackhole_state",
    "recovered_within_window",
    "first_loss_ns",
    "recover_ns",
    "last_loss_ns",
    "last_event_ns",
    "reply_count",
    "loss_line_count",
    "log_name",
]

CATEGORY_FIELDNAMES = [
    "category",
    "flow_count",
    "no_loss_count",
    "recovered_count",
    "unrecovered_count",
    "max_observed_blackhole_ms",
    "avg_observed_blackhole_ms",
]


@dataclass
class PingParseResult:
    blackhole_ms: float | None
    observed_blackhole_ms: float
    blackhole_state: str
    recovered_within_window: int
    first_loss_ns: int | None
    recover_ns: int | None
    last_loss_ns: int | None
    last_event_ns: int | None
    reply_count: int
    loss_count: int


def parse_args():
    p = argparse.ArgumentParser(
        description="Parse representative multi-flow ping logs into per-flow blackhole summaries."
    )
    p.add_argument("--flowset", required=True, help="CSV describing representative flows")
    p.add_argument("--logs-dir", required=True, help="Directory containing ping raw logs")
    p.add_argument("--out-dir", required=True, help="Directory to write parsed summaries")
    p.add_argument("--fault-wall-ns", required=True, type=int, help="Fault time in wall-clock ns")
    p.add_argument("--ping-interval-ms", required=True, type=float, help="Ping interval in milliseconds")
    return p.parse_args()


def ping_interval_ms_as_ns(ping_interval_ms):
    return int(ping_interval_ms * 1_000_000.0)


def extract_seq(msg):
    m = SEQ_RE.search(msg)
    return None if not m else int(m.group(1))


def _format_optional_int(value):
    return "" if value is None else str(value)


def _format_float(value):
    return f"{value:.3f}"


def _format_optional_float(value):
    return "" if value is None else f"{value:.3f}"


def parse_ping(ping_raw_path, fault_wall_ns, ping_interval_ms):
    first_loss_ns = None
    recover_ns = None
    last_loss_ns = None
    last_event_ns = None
    reply_count = 0
    loss_count = 0
    ping_interval_ns = ping_interval_ms_as_ns(ping_interval_ms)
    last_reply_seq = None
    last_reply_ts_ns = None

    with open(ping_raw_path, "r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            line = raw_line.strip()
            m = PING_RE.match(line)
            if not m:
                continue

            ts_ns = int(float(m.group(1)) * 1_000_000_000)
            msg = m.group(2)
            seq = extract_seq(msg)
            last_event_ns = ts_ns

            if "bytes from" in msg:
                reply_count += 1
                if ts_ns >= fault_wall_ns:
                    if (
                        first_loss_ns is None
                        and seq is not None
                        and last_reply_seq is not None
                        and seq > last_reply_seq + 1
                        and last_reply_ts_ns is not None
                    ):
                        first_loss_ns = max(fault_wall_ns, last_reply_ts_ns + ping_interval_ns)
                        recover_ns = ts_ns
                    elif first_loss_ns is not None and recover_ns is None:
                        recover_ns = ts_ns
                if seq is not None:
                    last_reply_seq = seq
                    last_reply_ts_ns = ts_ns
                continue

            if "no answer yet for icmp_seq=" in msg or "Destination Net Unreachable" in msg:
                loss_count += 1
                last_loss_ns = ts_ns
                if ts_ns >= fault_wall_ns and first_loss_ns is None:
                    if (
                        seq is not None
                        and last_reply_seq is not None
                        and seq >= last_reply_seq + 1
                        and last_reply_ts_ns is not None
                    ):
                        first_loss_ns = max(fault_wall_ns, last_reply_ts_ns + ping_interval_ns)
                    else:
                        first_loss_ns = ts_ns

    if first_loss_ns is None:
        state = "no_loss"
        blackhole_ms = 0.0
        observed_blackhole_ms = 0.0
        recovered_within_window = 0
    elif recover_ns is not None and recover_ns >= first_loss_ns:
        state = "recovered"
        blackhole_ms = (recover_ns - first_loss_ns) / 1_000_000.0
        observed_blackhole_ms = blackhole_ms
        recovered_within_window = 1
    else:
        state = "unrecovered"
        blackhole_ms = None
        end_ns = last_event_ns if last_event_ns is not None else first_loss_ns
        observed_blackhole_ms = max(0.0, (end_ns - first_loss_ns) / 1_000_000.0)
        recovered_within_window = 0

    return PingParseResult(
        blackhole_ms=blackhole_ms,
        observed_blackhole_ms=observed_blackhole_ms,
        blackhole_state=state,
        recovered_within_window=recovered_within_window,
        first_loss_ns=first_loss_ns,
        recover_ns=recover_ns,
        last_loss_ns=last_loss_ns,
        last_event_ns=last_event_ns,
        reply_count=reply_count,
        loss_count=loss_count,
    )


def parse_flow_logs(flowset_path, logs_dir, fault_wall_ns, ping_interval_ms):
    per_flow_rows = []
    by_category = defaultdict(list)

    with open(flowset_path, newline="", encoding="utf-8") as fh:
        for row in csv.DictReader(fh):
            flow_id = row["flow_id"]
            category = row["category"]
            log_name = row["log_name"]
            raw_path = os.path.join(logs_dir, log_name)
            parsed = parse_ping(raw_path, fault_wall_ns, ping_interval_ms)
            out_row = {
                "flow_id": flow_id,
                "category": category,
                "src_node": row["src_node"],
                "dst_node": row["dst_node"],
                "src_ip": row["src_ip"],
                "dst_ip": row["dst_ip"],
                "blackhole_ms": _format_optional_float(parsed.blackhole_ms),
                "observed_blackhole_ms": _format_float(parsed.observed_blackhole_ms),
                "blackhole_state": parsed.blackhole_state,
                "recovered_within_window": str(parsed.recovered_within_window),
                "first_loss_ns": _format_optional_int(parsed.first_loss_ns),
                "recover_ns": _format_optional_int(parsed.recover_ns),
                "last_loss_ns": _format_optional_int(parsed.last_loss_ns),
                "last_event_ns": _format_optional_int(parsed.last_event_ns),
                "reply_count": str(parsed.reply_count),
                "loss_line_count": str(parsed.loss_count),
                "log_name": log_name,
            }
            per_flow_rows.append(out_row)
            by_category[category].append(parsed)

    category_rows = []
    for category in sorted(by_category):
        vals = by_category[category]
        no_loss_count = sum(1 for item in vals if item.blackhole_state == "no_loss")
        recovered_count = sum(1 for item in vals if item.blackhole_state == "recovered")
        unrecovered_count = sum(1 for item in vals if item.blackhole_state == "unrecovered")
        observed = [item.observed_blackhole_ms for item in vals]
        category_rows.append(
            {
                "category": category,
                "flow_count": str(len(vals)),
                "no_loss_count": str(no_loss_count),
                "recovered_count": str(recovered_count),
                "unrecovered_count": str(unrecovered_count),
                "max_observed_blackhole_ms": _format_float(max(observed) if observed else 0.0),
                "avg_observed_blackhole_ms": _format_float(sum(observed) / len(observed) if observed else 0.0),
            }
        )

    return per_flow_rows, category_rows


def write_reports(out_dir, per_flow_rows, category_rows):
    os.makedirs(out_dir, exist_ok=True)

    with open(os.path.join(out_dir, "per_flow_blackhole.csv"), "w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=PER_FLOW_FIELDNAMES)
        writer.writeheader()
        writer.writerows(per_flow_rows)

    with open(os.path.join(out_dir, "category_summary.csv"), "w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=CATEGORY_FIELDNAMES)
        writer.writeheader()
        writer.writerows(category_rows)


def main():
    args = parse_args()
    per_flow_rows, category_rows = parse_flow_logs(
        args.flowset,
        args.logs_dir,
        args.fault_wall_ns,
        args.ping_interval_ms,
    )
    write_reports(args.out_dir, per_flow_rows, category_rows)


if __name__ == "__main__":
    main()
