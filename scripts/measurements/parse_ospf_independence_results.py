#!/usr/bin/env python3
import argparse
import csv
import math
import os
import re
from collections import defaultdict


CTRL_RE = re.compile(r"^CTRL,(\d+),(\d+),([^,]+),(sendmsg|sendmmsg),(-?\d+)$")
FIB_RE = re.compile(r"^FIB,(\d+),(\d+),(\d+),(\d+),(\d+)$")
PING_RE = re.compile(r"^\[(\d+\.\d+)\]\s+(.*)$")
SEQ_RE = re.compile(r"icmp_seq=(\d+)")


def parse_args():
    p = argparse.ArgumentParser(
        description="Parse OSPF independence experiment raw outputs into summary/CDF CSVs."
    )
    p.add_argument("--bt-raw", required=True, help="Raw bpftrace output file")
    p.add_argument("--ping-raw", required=True, help="Raw ping output file")
    p.add_argument("--out-dir", required=True, help="Directory to write parsed CSVs")
    p.add_argument("--fault-mono-ns", required=True, type=int, help="Fault time in CLOCK_MONOTONIC ns")
    p.add_argument("--fault-wall-ns", required=True, type=int, help="Fault time in wall clock ns")
    p.add_argument("--ping-interval-ms", required=True, type=float, help="Ping interval in milliseconds")
    return p.parse_args()


def ensure_dir(path):
    os.makedirs(path, exist_ok=True)


def quantile(sorted_vals, q):
    if not sorted_vals:
        return ""
    if len(sorted_vals) == 1:
        return sorted_vals[0]
    pos = q * (len(sorted_vals) - 1)
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return sorted_vals[lo]
    frac = pos - lo
    return sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * frac


def write_csv(path, header, rows):
    with open(path, "w", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh)
        writer.writerow(header)
        writer.writerows(rows)


def parse_bt(bt_raw_path, fault_mono_ns):
    ctrl_by_ns = defaultdict(list)
    fib_by_ns = defaultdict(list)
    fib_rows = []
    ctrl_rows = []

    with open(bt_raw_path, "r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            line = raw_line.strip()
            if not line:
                continue

            m = CTRL_RE.match(line)
            if m:
                ts_ns = int(m.group(1))
                ns_inum = int(m.group(2))
                comm = m.group(3)
                kind = m.group(4)
                ret = int(m.group(5))
                ctrl_rows.append((ts_ns, ns_inum, comm, kind, ret))
                if ts_ns < fault_mono_ns:
                    continue
                if kind == "sendmsg":
                    ctrl_by_ns[ns_inum].append(ts_ns)
                elif kind == "sendmmsg" and ret > 0:
                    ctrl_by_ns[ns_inum].extend([ts_ns] * ret)
                continue

            m = FIB_RE.match(line)
            if m:
                ts_ns = int(m.group(1))
                ns_inum = int(m.group(2))
                proto = int(m.group(3))
                dst_u32 = int(m.group(4))
                plen = int(m.group(5))
                fib_rows.append((ts_ns, ns_inum, proto, dst_u32, plen))
                if ts_ns >= fault_mono_ns:
                    fib_by_ns[ns_inum].append(ts_ns)
                continue

    return ctrl_by_ns, fib_by_ns, ctrl_rows, fib_rows


def parse_ping(ping_raw_path, fault_wall_ns, ping_interval_ms):
    first_loss_ns = None
    recover_ns = None
    reply_rows = []
    loss_rows = []
    ping_interval_ns = ping_interval_ms_as_ns(ping_interval_ms)
    last_reply_seq = None
    last_reply_ts_ns = None

    def extract_seq(msg):
        m = SEQ_RE.search(msg)
        return None if not m else int(m.group(1))

    with open(ping_raw_path, "r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            line = raw_line.strip()
            m = PING_RE.match(line)
            if not m:
                continue

            ts_ns = int(float(m.group(1)) * 1_000_000_000)
            msg = m.group(2)
            seq = extract_seq(msg)

            if "bytes from" in msg:
                reply_rows.append((ts_ns, msg))
                if ts_ns >= fault_wall_ns:
                    # Detect an implicit loss if replies skip one or more icmp_seq values.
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
                loss_rows.append((ts_ns, msg))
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

    if first_loss_ns is None or recover_ns is None or recover_ns < first_loss_ns:
        blackhole_ms = 0.0
    else:
        blackhole_ms = (recover_ns - first_loss_ns) / 1_000_000.0

    return blackhole_ms, first_loss_ns, recover_ns, reply_rows, loss_rows


def ping_interval_ms_as_ns(ping_interval_ms):
    return int(ping_interval_ms * 1_000_000.0)


def build_lag_pairs(ctrl_by_ns, fib_by_ns):
    pairs = []
    ns_stats = []

    for ns_inum in sorted(set(ctrl_by_ns) | set(fib_by_ns)):
        ctrl = sorted(ctrl_by_ns.get(ns_inum, []))
        fib = sorted(fib_by_ns.get(ns_inum, []))
        pair_count = min(len(ctrl), len(fib))
        valid_count = 0

        for idx in range(pair_count):
            ctrl_ts = ctrl[idx]
            fib_ts = fib[idx]
            lag_ns = fib_ts - ctrl_ts
            if lag_ns < 0:
                continue
            valid_count += 1
            pairs.append((ns_inum, idx + 1, ctrl_ts, fib_ts, lag_ns, lag_ns / 1_000.0))

        ns_stats.append((ns_inum, len(ctrl), len(fib), pair_count, valid_count))

    return pairs, ns_stats


def build_cdf_rows(lag_us_values):
    if not lag_us_values:
        return []
    sorted_vals = sorted(lag_us_values)
    total = len(sorted_vals)
    rows = []
    for idx, lag_us in enumerate(sorted_vals, start=1):
        rows.append((idx, total, idx / total, f"{lag_us:.3f}"))
    return rows


def build_fib_uniques(fib_rows, fault_mono_ns):
    after_fault = [row for row in fib_rows if row[0] >= fault_mono_ns]
    unique_prefixes = set()
    unique_ns_prefixes = set()
    unique_namespaces = set()

    for ts_ns, ns_inum, proto, dst_u32, plen in after_fault:
        unique_prefixes.add((dst_u32, plen))
        unique_ns_prefixes.add((ns_inum, dst_u32, plen))
        unique_namespaces.add(ns_inum)

    return after_fault, unique_prefixes, unique_ns_prefixes, unique_namespaces


def write_summary(
    out_dir,
    convergence_ms,
    blackhole_ms,
    lag_pairs,
    ctrl_rows,
    fib_rows,
    fault_mono_ns,
    fault_wall_ns,
    unique_prefix_count,
    unique_ns_prefix_count,
    unique_ns_count,
):
    lag_us_values = sorted([row[5] for row in lag_pairs])
    summary_rows = [
        ("fault_mono_ns", str(fault_mono_ns)),
        ("fault_wall_ns", str(fault_wall_ns)),
        ("ctrl_events_total", str(len(ctrl_rows))),
        ("fib_events_total", str(len(fib_rows))),
        ("unique_prefixes_after_fault", str(unique_prefix_count)),
        ("unique_ns_prefixes_after_fault", str(unique_ns_prefix_count)),
        ("unique_namespaces_after_fault", str(unique_ns_count)),
        ("lag_pair_count", str(len(lag_pairs))),
        ("convergence_ms", "" if convergence_ms is None else f"{convergence_ms:.3f}"),
        ("blackhole_ms", f"{blackhole_ms:.3f}"),
        ("lag_p50_us", "" if not lag_us_values else f"{quantile(lag_us_values, 0.50):.3f}"),
        ("lag_p90_us", "" if not lag_us_values else f"{quantile(lag_us_values, 0.90):.3f}"),
        ("lag_p99_us", "" if not lag_us_values else f"{quantile(lag_us_values, 0.99):.3f}"),
        ("lag_max_us", "" if not lag_us_values else f"{max(lag_us_values):.3f}"),
    ]
    write_csv(os.path.join(out_dir, "summary.csv"), ["metric", "value"], summary_rows)


def main():
    args = parse_args()
    ensure_dir(args.out_dir)

    ctrl_by_ns, fib_by_ns, ctrl_rows, fib_rows = parse_bt(args.bt_raw, args.fault_mono_ns)
    lag_pairs, ns_stats = build_lag_pairs(ctrl_by_ns, fib_by_ns)
    blackhole_ms, first_loss_ns, recover_ns, reply_rows, loss_rows = parse_ping(
        args.ping_raw, args.fault_wall_ns, args.ping_interval_ms
    )
    fib_after_fault, unique_prefixes, unique_ns_prefixes, unique_namespaces = build_fib_uniques(
        fib_rows, args.fault_mono_ns
    )

    convergence_ms = None
    if fib_after_fault:
        convergence_ms = (max(row[0] for row in fib_after_fault) - args.fault_mono_ns) / 1_000_000.0

    write_csv(
        os.path.join(args.out_dir, "ctrl_events.csv"),
        ["ts_ns", "ns_inum", "comm", "kind", "ret"],
        ctrl_rows,
    )
    write_csv(
        os.path.join(args.out_dir, "fib_events.csv"),
        ["ts_ns", "ns_inum", "proto", "dst_u32", "prefixlen"],
        fib_rows,
    )
    write_csv(
        os.path.join(args.out_dir, "lag_pairs.csv"),
        ["ns_inum", "pair_index", "ctrl_ts_ns", "fib_ts_ns", "lag_ns", "lag_us"],
        lag_pairs,
    )
    write_csv(
        os.path.join(args.out_dir, "lag_cdf.csv"),
        ["rank", "total", "cdf", "lag_us"],
        build_cdf_rows([row[5] for row in lag_pairs]),
    )
    write_csv(
        os.path.join(args.out_dir, "lag_ns_stats.csv"),
        ["ns_inum", "ctrl_count", "fib_count", "paired_count", "valid_nonnegative_pairs"],
        ns_stats,
    )
    write_csv(
        os.path.join(args.out_dir, "fib_uniques.csv"),
        ["metric", "value"],
        [
            ("unique_prefixes_after_fault", str(len(unique_prefixes))),
            ("unique_ns_prefixes_after_fault", str(len(unique_ns_prefixes))),
            ("unique_namespaces_after_fault", str(len(unique_namespaces))),
        ],
    )
    write_csv(
        os.path.join(args.out_dir, "ping_replies.csv"),
        ["ts_ns", "message"],
        reply_rows,
    )
    write_csv(
        os.path.join(args.out_dir, "ping_losses.csv"),
        ["ts_ns", "message"],
        loss_rows,
    )

    ping_summary_rows = [
        ("first_loss_ns", "" if first_loss_ns is None else str(first_loss_ns)),
        ("recover_ns", "" if recover_ns is None else str(recover_ns)),
        ("blackhole_ms", f"{blackhole_ms:.3f}"),
    ]
    write_csv(os.path.join(args.out_dir, "ping_summary.csv"), ["metric", "value"], ping_summary_rows)
    write_summary(
        args.out_dir,
        convergence_ms,
        blackhole_ms,
        lag_pairs,
        ctrl_rows,
        fib_rows,
        args.fault_mono_ns,
        args.fault_wall_ns,
        len(unique_prefixes),
        len(unique_ns_prefixes),
        len(unique_namespaces),
    )


if __name__ == "__main__":
    main()
