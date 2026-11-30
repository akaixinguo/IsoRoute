#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def index_rows(rows: list[dict[str, str]]) -> dict[tuple[str, int], dict[str, str]]:
    out: dict[tuple[str, int], dict[str, str]] = {}
    for row in rows:
        if row["protocol"] != "tcp":
            continue
        key = (row["family"], int(row["packet_size_bytes"]))
        out[key] = row
    return out


def plot_panel(
    ax: plt.Axes,
    family: str,
    packet_sizes: list[int],
    kernel: dict[tuple[str, int], dict[str, str]],
    fibypass: dict[tuple[str, int], dict[str, str]],
) -> None:
    x = np.arange(len(packet_sizes), dtype=float)
    width = 0.36

    def get(system_rows):
        means = [float(system_rows[(family, s)]["receiver_mbps_mean"]) for s in packet_sizes]
        stds = [float(system_rows[(family, s)]["receiver_mbps_std"]) for s in packet_sizes]
        return means, stds

    k_mean, k_std = get(kernel)
    f_mean, f_std = get(fibypass)

    ax.bar(
        x - width / 2,
        k_mean,
        width,
        yerr=k_std,
        capsize=3,
        label="Kernel",
        color="#0072b2",
        alpha=0.9,
    )
    ax.bar(
        x + width / 2,
        f_mean,
        width,
        yerr=f_std,
        capsize=3,
        label="FIBypass",
        color="#d55e00",
        alpha=0.9,
    )

    ax.set_xticks(x, [str(s) for s in packet_sizes])
    ax.set_xlabel("Packet size / block size (B)")
    ax.set_ylabel("TCP throughput (Mbps)")
    ax.set_title("Same plane" if family == "row" else "Across planes")
    ax.grid(True, axis="y", alpha=0.25)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot Kernel vs FIBypass TCP throughput as bar charts.")
    parser.add_argument("--kernel-summary-csv", required=True)
    parser.add_argument("--fibypass-summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument(
        "--packet-sizes",
        default="64,128,256,512,1024,1400",
        help="Comma-separated packet sizes (B) to plot",
    )
    parser.add_argument(
        "--title",
        default="Kernel vs FIBypass TCP throughput (10 repeats)",
    )
    args = parser.parse_args()

    packet_sizes = [int(x.strip()) for x in args.packet_sizes.split(",") if x.strip()]
    kernel_rows = index_rows(load_rows(Path(args.kernel_summary_csv)))
    fibypass_rows = index_rows(load_rows(Path(args.fibypass_summary_csv)))

    for family in ("row", "plane"):
        for s in packet_sizes:
            if (family, s) not in kernel_rows:
                raise RuntimeError(f"missing kernel tcp row for family={family} size={s}")
            if (family, s) not in fibypass_rows:
                raise RuntimeError(f"missing fibypass tcp row for family={family} size={s}")

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 10,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )

    fig, axes = plt.subplots(1, 2, figsize=(12.8, 4.2), constrained_layout=True)
    plot_panel(axes[0], "row", packet_sizes, kernel_rows, fibypass_rows)
    plot_panel(axes[1], "plane", packet_sizes, kernel_rows, fibypass_rows)
    axes[0].legend(frameon=False, loc="best")
    fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
