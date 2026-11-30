#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def plot_metric(
    ax: plt.Axes,
    rows: list[dict[str, str]],
    protocol: str,
    metric_mean: str,
    ylabel: str,
    title: str,
) -> None:
    system_colors = {"Kernel": "#0072b2", "FIBypass": "#d55e00"}
    family_markers = {"row": "o", "plane": "s"}
    family_labels = {"row": "Same plane", "plane": "Across planes"}

    for system in ("Kernel", "FIBypass"):
        for family in ("row", "plane"):
            points = sorted(
                [
                    row
                    for row in rows
                    if row["system"] == system
                    and row["protocol"] == protocol
                    and row["family"] == family
                ],
                key=lambda item: int(item["packet_size_bytes"]),
            )
            xs = [int(row["packet_size_bytes"]) for row in points]
            ys = [float(row[metric_mean]) for row in points]
            yerr_key = metric_mean.replace("_mean", "_std")
            yerr = [float(row[yerr_key]) for row in points]
            label = f"{system} / {family_labels[family]}"
            ax.errorbar(
                xs,
                ys,
                yerr=yerr,
                color=system_colors[system],
                marker=family_markers[family],
                linestyle="-" if system == "Kernel" else "--",
                linewidth=2.0,
                markersize=5,
                capsize=3,
                label=label,
            )

    ax.set_title(title)
    ax.set_xlabel("Packet size / block size (B)")
    ax.set_ylabel(ylabel)
    ax.grid(True, alpha=0.25)


def merge(kernel_csv: Path, fibypass_csv: Path) -> list[dict[str, str]]:
    merged: list[dict[str, str]] = []
    for row in load_rows(kernel_csv):
        r = dict(row)
        r["system"] = "Kernel"
        merged.append(r)
    for row in load_rows(fibypass_csv):
        r = dict(row)
        r["system"] = "FIBypass"
        merged.append(r)
    return merged


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot Kernel vs FIBypass iperf3 packet sweep.")
    parser.add_argument("--kernel-summary-csv", required=True)
    parser.add_argument("--fibypass-summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument(
        "--title",
        default="Kernel vs FIBypass iperf3 throughput vs packet size (10 repeats)",
    )
    args = parser.parse_args()

    rows = merge(Path(args.kernel_summary_csv), Path(args.fibypass_summary_csv))
    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 10,
            "axes.titlesize": 11,
            "legend.fontsize": 8,
        }
    )

    fig, axes = plt.subplots(1, 3, figsize=(14.6, 4.1), constrained_layout=True)
    plot_metric(
        axes[0],
        rows,
        protocol="tcp",
        metric_mean="receiver_mbps_mean",
        ylabel="TCP throughput (Mbps)",
        title="TCP",
    )
    plot_metric(
        axes[1],
        rows,
        protocol="udp",
        metric_mean="receiver_mbps_mean",
        ylabel="UDP receive throughput (Mbps)",
        title="UDP Throughput",
    )
    plot_metric(
        axes[2],
        rows,
        protocol="udp",
        metric_mean="lost_percent_mean",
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
