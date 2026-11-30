#!/usr/bin/env python3
import argparse
import csv
import statistics
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        rows = list(csv.DictReader(fh))
    return rows


def pick_metric(rows: list[dict[str, str]], requested: str) -> str:
    if requested != "auto":
        return requested
    if rows and "avg_fib_table_insert_us" in rows[0]:
        return "avg_fib_table_insert_us"
    return "avg_fib_insert_alias_us"


def aggregate_rows(rows: list[dict[str, str]], metric: str, error_bar: str) -> list[dict[str, str]]:
    grouped: dict[int, list[dict[str, str]]] = {}
    for row in rows:
        grouped.setdefault(int(row["fib_size"]), []).append(row)

    result: list[dict[str, str]] = []
    for fib_size in sorted(grouped):
        group = grouped[fib_size]
        values = [float(row[metric]) for row in group]
        measure_values = [float(row["measure_routes_per_s"]) for row in group]
        stddev = statistics.stdev(values) if len(values) > 1 else 0.0
        sem = (stddev / (len(values) ** 0.5)) if len(values) > 1 else 0.0
        error_value = sem if error_bar == "sem" else stddev
        result.append(
            {
                "fib_size": str(fib_size),
                "repeats": str(len(group)),
                "metric": metric,
                "metric_mean_us": f"{statistics.mean(values):.3f}",
                "metric_std_us": f"{stddev:.3f}",
                "metric_sem_us": f"{sem:.3f}",
                "metric_error_bar_us": f"{error_value:.3f}",
                "error_bar": error_bar,
                "metric_min_us": f"{min(values):.3f}",
                "metric_max_us": f"{max(values):.3f}",
                "measure_routes_per_s_mean": f"{statistics.mean(measure_values):.2f}",
                "capture_statuses": ";".join(row["capture_status"] for row in group),
                "out_dirs": ";".join(row["out_dir"] for row in group),
            }
        )
    return result


def metric_label(metric: str) -> str:
    if metric == "avg_fib_table_insert_us":
        return "Avg fib_table_insert"
    if metric == "avg_fib_insert_alias_us":
        return "Avg fib_insert_alias"
    return metric


def write_plot_summary(path: Path, rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(
            [
                "fib_size",
                "repeats",
                "metric",
                "metric_mean_us",
                "metric_std_us",
                "metric_sem_us",
                "metric_error_bar_us",
                "error_bar",
                "metric_min_us",
                "metric_max_us",
                "measure_routes_per_s_mean",
                "capture_statuses",
                "out_dirs",
            ]
        )
        for row in rows:
            writer.writerow(
                [
                    row["fib_size"],
                    row["repeats"],
                    row["metric"],
                    row["metric_mean_us"],
                    row["metric_std_us"],
                    row["metric_sem_us"],
                    row["metric_error_bar_us"],
                    row["error_bar"],
                    row["metric_min_us"],
                    row["metric_max_us"],
                    row["measure_routes_per_s_mean"],
                    row["capture_statuses"],
                    row["out_dirs"],
                ]
            )


def plot(rows: list[dict[str, str]], output: Path, title: str, metric: str) -> None:
    fib_sizes = [int(row["fib_size"]) for row in rows]
    latency_us = [float(row["metric_mean_us"]) for row in rows]
    error_us = [float(row["metric_error_bar_us"]) for row in rows]

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    fig, ax = plt.subplots(figsize=(6.4, 4.0), constrained_layout=True)
    ax.errorbar(
        fib_sizes,
        latency_us,
        yerr=error_us,
        color="#009e73",
        marker="o",
        linewidth=2.0,
        markersize=5,
        capsize=3,
        label=metric_label(metric),
    )
    ax.set_xscale("log")
    ax.set_xlabel("FIB Size (routes in table)")
    ax.set_ylabel("Per-route Insertion Latency (us)")
    ax.set_title(title)
    ax.grid(True, which="major", axis="both", alpha=0.25)
    ax.legend(frameon=False, loc="best")

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot Figure 3(a) single-namespace FIB latency.")
    parser.add_argument("--summary-csv", required=True, help="Input summary.csv from run_fig3a_single_ns_fib_latency.sh")
    parser.add_argument("--output", required=True, help="Output image path (.png or .pdf)")
    parser.add_argument("--plot-summary-out", default="", help="Optional plot summary CSV output path")
    parser.add_argument(
        "--metric",
        default="auto",
        help="Metric column to plot, default auto (prefers avg_fib_table_insert_us)",
    )
    parser.add_argument(
        "--title",
        default="Figure 3(a): Single-namespace FIB Insert Latency vs. FIB Size",
        help="Plot title",
    )
    parser.add_argument(
        "--error-bar",
        choices=["std", "sem"],
        default="std",
        help="Error bar mode: std for sample standard deviation, sem for standard error of the mean",
    )
    args = parser.parse_args()

    raw_rows = load_rows(Path(args.summary_csv))
    metric = pick_metric(raw_rows, args.metric)
    rows = aggregate_rows(raw_rows, metric, args.error_bar)
    plot(rows, Path(args.output), args.title, metric)
    if args.plot_summary_out:
        write_plot_summary(Path(args.plot_summary_out), rows)


if __name__ == "__main__":
    main()
