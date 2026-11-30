#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot iperf3 TCP throughput vs packet size.")
    parser.add_argument("--summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--title", default="TCP throughput vs packet size")
    args = parser.parse_args()

    rows = [row for row in load_rows(Path(args.summary_csv)) if row["protocol"] == "tcp"]
    colors = {"row": "#0072b2", "plane": "#d55e00"}
    markers = {"row": "o", "plane": "s"}
    labels = {"row": "Same plane", "plane": "Across planes"}

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    fig, ax = plt.subplots(1, 1, figsize=(6.6, 3.8), constrained_layout=True)
    for family in ("row", "plane"):
        points = sorted(
            [row for row in rows if row["family"] == family],
            key=lambda item: int(item["packet_size_bytes"]),
        )
        xs = [int(row["packet_size_bytes"]) for row in points]
        ys = [float(row["receiver_mbps_mean"]) for row in points]
        yerr = [float(row["receiver_mbps_std"]) for row in points]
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

    ax.set_title(args.title)
    ax.set_xlabel("Packet size / block size (B)")
    ax.set_ylabel("TCP throughput (Mbps)")
    ax.grid(True, alpha=0.25)
    ax.legend(frameon=False, loc="best")

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
