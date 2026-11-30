#!/usr/bin/env python3
import argparse
import csv
import math
import re
import statistics
import subprocess
from datetime import datetime
from pathlib import Path


CONTAINER_RE = re.compile(r"(?P<prefix>.+-S)(?P<plane>\d+)_(?P<sat>\d+)$")
PING_TIME_RE = re.compile(r"time=([0-9.]+)")
PING_STATS_RE = re.compile(r"(?P<tx>\d+)\s+packets transmitted,\s+(?P<rx>\d+)\s+packets received")


def parse_hops(text: str) -> list[int]:
    hops = []
    for part in text.split(","):
        part = part.strip()
        if not part:
            continue
        hops.append(int(part))
    return hops


def parse_src(container_name: str) -> tuple[str, int, int]:
    match = CONTAINER_RE.fullmatch(container_name)
    if not match:
        raise ValueError(f"Unsupported container name format: {container_name}")
    return match.group("prefix"), int(match.group("plane")), int(match.group("sat"))


def run_cmd(command: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(command, text=True, capture_output=True, check=False)


def ping_target(
    src_container: str,
    dest_ip: str,
    source_ip: str,
    warmup_count: int,
    ping_count: int,
    interval_s: float,
    timeout_s: int,
) -> tuple[int, int, list[float], str]:
    source_arg = f"-I {source_ip} " if source_ip else ""
    if warmup_count > 0:
        run_cmd(
            [
                "docker",
                "exec",
                src_container,
                "sh",
                "-lc",
                f"ping {source_arg}-c {warmup_count} -W {timeout_s} {dest_ip} >/dev/null 2>&1 || true",
            ]
        )

    result = run_cmd(
        [
            "docker",
            "exec",
            src_container,
            "sh",
            "-lc",
            f"ping {source_arg}-c {ping_count} -i {interval_s} -W {timeout_s} {dest_ip}",
        ]
    )
    stdout = result.stdout or ""
    times = [float(value) for value in PING_TIME_RE.findall(stdout)]
    stats_match = PING_STATS_RE.search(stdout)
    tx = int(stats_match.group("tx")) if stats_match else ping_count
    rx = int(stats_match.group("rx")) if stats_match else len(times)
    return tx, rx, times, stdout


def row_dest(container_prefix: str, src_plane: int, src_sat: int, hop: int) -> tuple[str, str]:
    dest_plane = src_plane
    dest_sat = src_sat + hop
    return f"{container_prefix}{dest_plane}_{dest_sat}", f"10.{dest_plane}.{dest_sat}.1"


def plane_dest(container_prefix: str, src_plane: int, src_sat: int, hop: int) -> tuple[str, str]:
    dest_plane = src_plane + hop
    dest_sat = src_sat
    return f"{container_prefix}{dest_plane}_{dest_sat}", f"10.{dest_plane}.{dest_sat}.1"


def write_csv(path: Path, rows: list[dict[str, object]], fieldnames: list[str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        for row in rows:
            writer.writerow(row)


def fmt_float(value: float) -> str:
    if math.isnan(value):
        return ""
    return f"{value:.3f}"


def main() -> None:
    parser = argparse.ArgumentParser(description="Run FIBypass dataplane delay sweep for Figure 11 style validation.")
    parser.add_argument("--src-container", default="fibypass-mesh-S1_1", help="Source container name")
    parser.add_argument("--link-delay-ms", type=float, default=5.0, help="Configured one-way per-link delay")
    parser.add_argument("--row-hops", default="1,2,3,5,8,10", help="Comma-separated hop distances along same orbital ring")
    parser.add_argument("--plane-hops", default="1,2,3,5,8,10", help="Comma-separated hop distances across orbital planes")
    parser.add_argument("--warmup-count", type=int, default=2, help="Warmup ping count per destination")
    parser.add_argument("--ping-count", type=int, default=10, help="Measured ping count per destination")
    parser.add_argument("--repeats", type=int, default=1, help="Number of repeats per destination")
    parser.add_argument("--interval-s", type=float, default=0.2, help="Ping interval in seconds")
    parser.add_argument("--timeout-s", type=int, default=1, help="Ping timeout in seconds")
    parser.add_argument(
        "--source-ip",
        default="",
        help="Optional source IP to bind ping packets, e.g. loopback 10.x.y.1 in kernel mode",
    )
    parser.add_argument(
        "--families",
        default="row,plane",
        help="Comma-separated destination families to run: row,plane",
    )
    parser.add_argument("--output-dir", default="", help="Output directory; defaults to paper/fibypass-paper/figures/fig11_dataplane_delay_<timestamp>")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[2]
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    output_dir = (
        Path(args.output_dir).resolve()
        if args.output_dir
        else repo_root / "paper" / "fibypass-paper" / "figures" / f"fig11_dataplane_delay_{timestamp}"
    )
    output_dir.mkdir(parents=True, exist_ok=True)

    container_prefix, src_plane, src_sat = parse_src(args.src_container)
    sample_rows: list[dict[str, object]] = []
    repeat_summary_rows: list[dict[str, object]] = []
    aggregate_summary_rows: list[dict[str, object]] = []

    selected_families = {item.strip() for item in args.families.split(",") if item.strip()}
    families = [
        ("row", parse_hops(args.row_hops), row_dest),
        ("plane", parse_hops(args.plane_hops), plane_dest),
    ]

    for family, hops, builder in families:
        if family not in selected_families:
            continue
        for hop in hops:
            dest_container, dest_ip = builder(container_prefix, src_plane, src_sat, hop)
            expected_rtt_ms = 2.0 * hop * args.link_delay_ms
            all_times: list[float] = []
            repeat_medians: list[float] = []
            repeat_means: list[float] = []
            total_tx = 0
            total_rx = 0

            for repeat_index in range(1, args.repeats + 1):
                tx, rx, times, raw_stdout = ping_target(
                    src_container=args.src_container,
                    dest_ip=dest_ip,
                    source_ip=args.source_ip,
                    warmup_count=args.warmup_count,
                    ping_count=args.ping_count,
                    interval_s=args.interval_s,
                    timeout_s=args.timeout_s,
                )
                total_tx += tx
                total_rx += rx
                all_times.extend(times)
                raw_path = output_dir / f"raw_ping_{family}_{hop:02d}hop_repeat{repeat_index:02d}.txt"
                raw_path.write_text(raw_stdout, encoding="utf-8")

                for seq, rtt_ms in enumerate(times, start=1):
                    sample_rows.append(
                        {
                            "family": family,
                            "hop_count": hop,
                            "repeat_index": repeat_index,
                            "src_container": args.src_container,
                            "dest_container": dest_container,
                            "dest_loopback": dest_ip,
                            "expected_rtt_ms": f"{expected_rtt_ms:.3f}",
                            "sample_index": seq,
                            "rtt_ms": f"{rtt_ms:.3f}",
                        }
                    )

                loss_pct = 100.0 * (tx - rx) / tx if tx else math.nan
                median_ms = statistics.median(times) if times else math.nan
                mean_ms = statistics.mean(times) if times else math.nan
                std_ms = statistics.stdev(times) if len(times) > 1 else 0.0
                min_ms = min(times) if times else math.nan
                max_ms = max(times) if times else math.nan
                abs_error_ms = mean_ms - expected_rtt_ms if times else math.nan
                rel_error_pct = (abs_error_ms / expected_rtt_ms * 100.0) if times and expected_rtt_ms else math.nan
                if times:
                    repeat_medians.append(median_ms)
                    repeat_means.append(mean_ms)

                repeat_summary_rows.append(
                    {
                        "family": family,
                        "hop_count": hop,
                        "repeat_index": repeat_index,
                        "src_container": args.src_container,
                        "dest_container": dest_container,
                        "dest_loopback": dest_ip,
                        "expected_rtt_ms": f"{expected_rtt_ms:.3f}",
                        "tx": tx,
                        "rx": rx,
                        "loss_pct": fmt_float(loss_pct),
                        "min_ms": fmt_float(min_ms),
                        "median_ms": fmt_float(median_ms),
                        "mean_ms": fmt_float(mean_ms),
                        "max_ms": fmt_float(max_ms),
                        "std_ms": fmt_float(std_ms),
                        "abs_error_ms": fmt_float(abs_error_ms),
                        "rel_error_pct": fmt_float(rel_error_pct),
                        "raw_ping_log": raw_path.name,
                    }
                )

            aggregate_loss_pct = 100.0 * (total_tx - total_rx) / total_tx if total_tx else math.nan
            agg_median_ms = statistics.median(all_times) if all_times else math.nan
            agg_mean_ms = statistics.mean(all_times) if all_times else math.nan
            agg_std_ms = statistics.stdev(all_times) if len(all_times) > 1 else 0.0
            agg_min_ms = min(all_times) if all_times else math.nan
            agg_max_ms = max(all_times) if all_times else math.nan
            repeat_median_mean_ms = statistics.mean(repeat_medians) if repeat_medians else math.nan
            repeat_median_std_ms = statistics.stdev(repeat_medians) if len(repeat_medians) > 1 else 0.0
            repeat_mean_mean_ms = statistics.mean(repeat_means) if repeat_means else math.nan
            repeat_mean_std_ms = statistics.stdev(repeat_means) if len(repeat_means) > 1 else 0.0
            abs_error_ms = agg_mean_ms - expected_rtt_ms if all_times else math.nan
            rel_error_pct = (abs_error_ms / expected_rtt_ms * 100.0) if all_times and expected_rtt_ms else math.nan

            aggregate_summary_rows.append(
                {
                    "family": family,
                    "hop_count": hop,
                    "src_container": args.src_container,
                    "dest_container": dest_container,
                    "dest_loopback": dest_ip,
                    "expected_rtt_ms": f"{expected_rtt_ms:.3f}",
                    "repeats": args.repeats,
                    "samples_per_repeat": args.ping_count,
                    "total_tx": total_tx,
                    "total_rx": total_rx,
                    "loss_pct": fmt_float(aggregate_loss_pct),
                    "min_ms": fmt_float(agg_min_ms),
                    "median_ms": fmt_float(agg_median_ms),
                    "mean_ms": fmt_float(agg_mean_ms),
                    "max_ms": fmt_float(agg_max_ms),
                    "std_ms": fmt_float(agg_std_ms),
                    "repeat_median_mean_ms": fmt_float(repeat_median_mean_ms),
                    "repeat_median_std_ms": fmt_float(repeat_median_std_ms),
                    "repeat_mean_mean_ms": fmt_float(repeat_mean_mean_ms),
                    "repeat_mean_std_ms": fmt_float(repeat_mean_std_ms),
                    "abs_error_ms": fmt_float(abs_error_ms),
                    "rel_error_pct": fmt_float(rel_error_pct),
                }
            )

    write_csv(
        output_dir / "fibypass_dataplane_delay_samples.csv",
        sample_rows,
        [
            "family",
            "hop_count",
            "repeat_index",
            "src_container",
            "dest_container",
            "dest_loopback",
            "expected_rtt_ms",
            "sample_index",
            "rtt_ms",
        ],
    )
    write_csv(
        output_dir / "fibypass_dataplane_delay_repeat_summary.csv",
        repeat_summary_rows,
        [
            "family",
            "hop_count",
            "repeat_index",
            "src_container",
            "dest_container",
            "dest_loopback",
            "expected_rtt_ms",
            "tx",
            "rx",
            "loss_pct",
            "min_ms",
            "median_ms",
            "mean_ms",
            "max_ms",
            "std_ms",
            "abs_error_ms",
            "rel_error_pct",
            "raw_ping_log",
        ],
    )
    write_csv(
        output_dir / "fibypass_dataplane_delay_summary.csv",
        aggregate_summary_rows,
        [
            "family",
            "hop_count",
            "src_container",
            "dest_container",
            "dest_loopback",
            "expected_rtt_ms",
            "repeats",
            "samples_per_repeat",
            "total_tx",
            "total_rx",
            "loss_pct",
            "min_ms",
            "median_ms",
            "mean_ms",
            "max_ms",
            "std_ms",
            "repeat_median_mean_ms",
            "repeat_median_std_ms",
            "repeat_mean_mean_ms",
            "repeat_mean_std_ms",
            "abs_error_ms",
            "rel_error_pct",
        ],
    )

    meta_path = output_dir / "README.txt"
    meta_path.write_text(
        "\n".join(
            [
                "FIBypass dataplane delay sweep",
                f"source_container={args.src_container}",
                f"source_ip={args.source_ip}",
                f"container_prefix={container_prefix}",
                f"source_plane={src_plane}",
                f"source_sat={src_sat}",
                f"link_delay_ms={args.link_delay_ms}",
                f"row_hops={args.row_hops}",
                f"plane_hops={args.plane_hops}",
                f"families={args.families}",
                f"warmup_count={args.warmup_count}",
                f"ping_count={args.ping_count}",
                f"repeats={args.repeats}",
                f"interval_s={args.interval_s}",
                f"timeout_s={args.timeout_s}",
            ]
        )
        + "\n",
        encoding="utf-8",
    )

    print(output_dir)


if __name__ == "__main__":
    main()
