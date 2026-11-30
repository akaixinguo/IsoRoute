#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def plot_metric(ax, rows, protocol: str, metric: str, ylabel: str, title: str) -> None:
    colors = {"row": "#0072b2", "plane": "#d55e00"}
    markers = {"row": "o", "plane": "s"}
    labels = {"row": "Same plane", "plane": "Across planes"}
    for family in ("row", "plane"):
        points = sorted(
            [
                row
                for row in rows
                if row["protocol"] == protocol and row["family"] == family
            ],
            key=lambda item: int(item["packet_size_bytes"]),
        )
        xs = [int(row["packet_size_bytes"]) for row in points]
        ys = [float(row[metric]) for row in points]
        yerr_key = metric.replace("_mean", "_std")
        yerr = [float(row[yerr_key]) for row in points]
        ax.errorbar(
            xs,
            ys,
            yerr=yerr,
            color=colors[family],
            marker=markers[family],
            linewidth=2.0,
            markersize=5,
            capsize=3,
            label=labels[family],
        )
    ax.set_title(title)
    ax.set_xlabel("Packet size / block size (B)")
    ax.set_ylabel(ylabel)
    ax.grid(True, alpha=0.25)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot kernel iperf3 packet sweep summary.")
    parser.add_argument("--summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument(
        "--title",
        default="Kernel iperf3 throughput vs packet size",
    )
    args = parser.parse_args()

    rows = load_rows(Path(args.summary_csv))
    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 10,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )

    fig, axes = plt.subplots(1, 3, figsize=(13.5, 4.0), constrained_layout=True)
    plot_metric(
        axes[0],
        rows,
        protocol="tcp",
        metric="receiver_mbps_mean",
        ylabel="TCP throughput (Mbps)",
        title="TCP",
    )
    plot_metric(
        axes[1],
        rows,
        protocol="udp",
        metric="receiver_mbps_mean",
        ylabel="UDP receive throughput (Mbps)",
        title="UDP Throughput",
    )
    plot_metric(
        axes[2],
        rows,
        protocol="udp",
        metric="lost_percent_mean",
        ylabel="UDP loss (%)",
        title="UDP Loss",
    )
    axes[0].legend(frameon=False, loc="best")
    fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
