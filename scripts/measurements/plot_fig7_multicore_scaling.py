#!/usr/bin/env python3
import argparse
import csv
import statistics
from collections import defaultdict
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def normalize_preaggregated_rows(rows: list[dict[str, str]]) -> list[dict[str, str]]:
    result: list[dict[str, str]] = []
    for row in rows:
        system = row["system"]
        if system == "kernel_socket1":
            system = "kernel"
        elif system == "socket1_only":
            system = "fibypass"
        result.append(
            {
                "system": system,
                "cores": row["cores"],
                "repeats": row.get("runs", ""),
                "metric": "preaggregated",
                "mean": row.get("mean_rps", ""),
                "std": row.get("stddev_rps", ""),
                "sem": "",
                "error_bar": row.get("ci95_rps", ""),
                "speedup": "",
                "efficiency": row.get("efficiency_vs_1c", ""),
            }
        )
    return result


def aggregate_rows(rows: list[dict[str, str]], metric: str, error_bar: str) -> list[dict[str, str]]:
    grouped: dict[tuple[str, int], list[dict[str, str]]] = defaultdict(list)
    for row in rows:
        grouped[(row["system"], int(row["cores"]))].append(row)

    baseline_by_system: dict[str, float] = {}
    result: list[dict[str, str]] = []
    for system, cores in sorted(grouped):
        values = [float(row[metric]) for row in grouped[(system, cores)] if row[metric] != ""]
        mean = statistics.mean(values)
        std = statistics.stdev(values) if len(values) > 1 else 0.0
        sem = std / (len(values) ** 0.5) if len(values) > 1 else 0.0
        if system not in baseline_by_system:
            baseline_by_system[system] = mean
        speedup = mean / baseline_by_system[system] if baseline_by_system[system] else 0.0
        efficiency = speedup / cores if cores > 0 else 0.0
        result.append(
            {
                "system": system,
                "cores": str(cores),
                "repeats": str(len(values)),
                "metric": metric,
                "mean": f"{mean:.6f}",
                "std": f"{std:.6f}",
                "sem": f"{sem:.6f}",
                "error_bar": f"{(sem if error_bar == 'sem' else std):.6f}",
                "speedup": f"{speedup:.6f}",
                "efficiency": f"{efficiency:.6f}",
            }
        )
    return result


def prepare_rows(rows: list[dict[str, str]], metric: str, error_bar: str) -> list[dict[str, str]]:
    if rows and {"mean_rps", "ci95_rps", "efficiency_vs_1c"}.issubset(rows[0].keys()):
        return normalize_preaggregated_rows(rows)
    return aggregate_rows(rows, metric, error_bar)


def write_plot_summary(path: Path, rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(
            [
                "system",
                "cores",
                "repeats",
                "metric",
                "mean",
                "std",
                "sem",
                "error_bar",
                "speedup",
                "efficiency",
            ]
        )
        for row in rows:
            writer.writerow(
                [
                    row["system"],
                    row["cores"],
                    row["repeats"],
                    row["metric"],
                    row["mean"],
                    row["std"],
                    row["sem"],
                    row["error_bar"],
                    row["speedup"],
                    row["efficiency"],
                ]
            )


def plot(rows: list[dict[str, str]], output: Path, title: str) -> None:
    systems = ["kernel", "fibypass"]
    labels = {"kernel": "Kernel", "fibypass": "FIBypass"}
    colors = {"kernel": "#7f8c8d", "fibypass": "#8e44ad"}
    markers = {"kernel": "o", "fibypass": "s"}

    plt.rcParams.update(
        {
            "font.size": 11,
            "axes.labelsize": 12,
            "axes.titlesize": 18,
            "legend.fontsize": 10,
        }
    )

    fig, ax = plt.subplots(figsize=(5.8, 4.6), constrained_layout=True)
    fibypass_rows = [row for row in rows if row["system"] == "fibypass"]
    if fibypass_rows:
        fibypass_rows.sort(key=lambda row: int(row["cores"]))
        base = float(fibypass_rows[0]["mean"])
        ideal_x = np.array([int(row["cores"]) for row in fibypass_rows], dtype=float)
        ideal_y = (ideal_x / ideal_x[0]) * base / 1e6
        ax.plot(
            ideal_x,
            ideal_y,
            linestyle="--",
            linewidth=2.0,
            color="#bdc3c7",
            label="Ideal Linear",
            zorder=1,
        )

    for system in systems:
        system_rows = [row for row in rows if row["system"] == system]
        if not system_rows:
            continue
        system_rows.sort(key=lambda row: int(row["cores"]))
        cores = [int(row["cores"]) for row in system_rows]
        mean = [float(row["mean"]) / 1e6 for row in system_rows]
        err = [float(row["error_bar"]) / 1e6 for row in system_rows]

        ax.errorbar(
            cores,
            mean,
            yerr=err,
            color=colors[system],
            marker=markers[system],
            linewidth=2.8,
            markersize=8,
            capsize=3,
            label=labels[system],
            zorder=3,
        )

    ax.set_title(title)
    ax.set_xlabel("CPU Cores / Workers")
    ax.set_ylabel("Throughput (Mroutes/s)")
    ax.set_xticks([1, 2, 4, 8, 16])
    ax.set_xlim(0.8, 16.4)
    ymax = max(float(row["mean"]) + float(row["error_bar"]) for row in rows) / 1e6
    ax.set_ylim(0.0, ymax * 1.22)
    ax.grid(True, which="major", axis="both", alpha=0.35)
    ax.legend(loc="upper left", frameon=True, framealpha=0.9)
    for spine in ax.spines.values():
        spine.set_linewidth(1.0)

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot Figure 7 multi-core scaling.")
    parser.add_argument("--summary-csv", required=True, help="Input summary.csv from run_fig7_multicore_scaling.sh")
    parser.add_argument("--output", required=True, help="Output image path (.png or .pdf)")
    parser.add_argument("--plot-summary-out", default="", help="Optional plot summary CSV output path")
    parser.add_argument(
        "--metric",
        default="ebpf_rps",
        help="Metric column to aggregate and plot (default: ebpf_rps)",
    )
    parser.add_argument(
        "--error-bar",
        choices=["std", "sem"],
        default="sem",
        help="Error bar mode",
    )
    parser.add_argument(
        "--title",
        default="Figure 7: Multi-core Scaling",
        help="Plot title",
    )
    args = parser.parse_args()

    raw_rows = load_rows(Path(args.summary_csv))
    rows = prepare_rows(raw_rows, args.metric, args.error_bar)
    plot(rows, Path(args.output), args.title)
    if args.plot_summary_out:
        write_plot_summary(Path(args.plot_summary_out), rows)


if __name__ == "__main__":
    main()
