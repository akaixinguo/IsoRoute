#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def by_key(rows: list[dict[str, str]]) -> dict[tuple[str, int], dict[str, str]]:
    return {(row["family"], int(row["hop_count"])): row for row in rows}


def plot_family(
    ax: plt.Axes,
    family: str,
    kernel_rows: dict[tuple[str, int], dict[str, str]],
    fibypass_rows: dict[tuple[str, int], dict[str, str]],
) -> None:
    family_title = {"row": "Same Plane", "plane": "Across Planes"}[family]
    systems = [
        ("Kernel", kernel_rows, "#0072b2", "o"),
        ("FIBypass", fibypass_rows, "#d55e00", "s"),
    ]

    max_expected = 0.0
    max_measured = 0.0
    for label, rows, color, marker in systems:
        points = sorted(
            (key, row) for key, row in rows.items() if key[0] == family
        )
        expected = [float(row["expected_rtt_ms"]) for _, row in points]
        median = [float(row["median_ms"]) for _, row in points]
        err = [
            float(row.get("repeat_median_std_ms") or row.get("std_ms") or 0.0)
            for _, row in points
        ]
        max_expected = max(max_expected, max(expected))
        max_measured = max(
            max_measured,
            max(measured + measured_err for measured, measured_err in zip(median, err)),
        )
        ax.errorbar(
            expected,
            median,
            yerr=err,
            label=label,
            color=color,
            marker=marker,
            linewidth=2.0,
            markersize=5,
            capsize=3,
        )

    line_max = max(max_expected, max_measured) * 1.08 if max_expected or max_measured else 1.0
    ax.plot(
        [0.0, line_max],
        [0.0, line_max],
        linestyle="--",
        linewidth=1.2,
        color="#666666",
        label="Ideal y=x",
    )
    ax.set_xlim(left=0.0, right=line_max)
    ax.set_ylim(bottom=0.0, top=line_max)
    ax.set_title(family_title)
    ax.set_xlabel("Expected RTT (ms)")
    ax.grid(True, alpha=0.25)


def plot(
    kernel_summary: Path,
    fibypass_summary: Path,
    output: Path,
    title: str,
) -> None:
    kernel_rows = by_key(load_rows(kernel_summary))
    fibypass_rows = by_key(load_rows(fibypass_summary))

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    fig, axes = plt.subplots(1, 2, figsize=(9.2, 4.2), constrained_layout=True)
    plot_family(axes[0], "row", kernel_rows, fibypass_rows)
    plot_family(axes[1], "plane", kernel_rows, fibypass_rows)
    axes[0].set_ylabel("Measured Median RTT (ms)")
    axes[0].legend(frameon=False, loc="upper left")
    fig.suptitle(title)

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Plot Figure 11 comparison between kernel and FIBypass."
    )
    parser.add_argument("--kernel-summary-csv", required=True, help="Kernel summary CSV")
    parser.add_argument("--fibypass-summary-csv", required=True, help="FIBypass summary CSV")
    parser.add_argument("--output", required=True, help="Output plot path (.png or .pdf)")
    parser.add_argument(
        "--title",
        default="Figure 11: RTT vs Configured Delay",
        help="Figure title",
    )
    args = parser.parse_args()

    plot(
        kernel_summary=Path(args.kernel_summary_csv),
        fibypass_summary=Path(args.fibypass_summary_csv),
        output=Path(args.output),
        title=args.title,
    )


if __name__ == "__main__":
    main()
