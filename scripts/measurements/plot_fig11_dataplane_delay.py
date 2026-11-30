#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def plot(rows: list[dict[str, str]], output: Path, title: str) -> None:
    families = ["row", "plane"]
    labels = {"row": "Same plane", "plane": "Across planes"}
    colors = {"row": "#0072b2", "plane": "#d55e00"}
    markers = {"row": "o", "plane": "s"}

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    fig, ax = plt.subplots(figsize=(6.2, 4.2), constrained_layout=True)

    max_expected = 0.0
    for family in families:
        family_rows = [row for row in rows if row["family"] == family]
        if not family_rows:
            continue
        family_rows.sort(key=lambda row: int(row["hop_count"]))
        expected = [float(row["expected_rtt_ms"]) for row in family_rows]
        median = [float(row["median_ms"]) for row in family_rows]
        err = [
            float(row.get("repeat_median_std_ms") or row.get("std_ms") or 0.0)
            for row in family_rows
        ]
        max_expected = max(max_expected, max(expected))
        ax.errorbar(
            expected,
            median,
            yerr=err,
            color=colors[family],
            marker=markers[family],
            linewidth=2.0,
            markersize=5,
            capsize=3,
            label=labels[family],
        )

    if max_expected > 0:
        line_max = max_expected * 1.08
        ax.plot([0.0, line_max], [0.0, line_max], linestyle="--", linewidth=1.2, color="#666666", label="Ideal y=x")
        ax.set_xlim(left=0.0, right=line_max)
        ax.set_ylim(bottom=0.0, top=line_max)

    ax.set_xlabel("Expected RTT (ms)")
    ax.set_ylabel("Measured Median RTT (ms)")
    ax.set_title(title)
    ax.grid(True, alpha=0.25)
    ax.legend(frameon=False, loc="upper left")

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot Figure 11 dataplane delay preservation.")
    parser.add_argument("--summary-csv", required=True, help="Input summary CSV from run_fig11_dataplane_delay_sweep.py")
    parser.add_argument("--output", required=True, help="Output plot path (.png or .pdf)")
    parser.add_argument(
        "--title",
        default="Figure 11: FIBypass RTT vs Configured Delay",
        help="Plot title",
    )
    args = parser.parse_args()

    plot(load_rows(Path(args.summary_csv)), Path(args.output), args.title)


if __name__ == "__main__":
    main()
