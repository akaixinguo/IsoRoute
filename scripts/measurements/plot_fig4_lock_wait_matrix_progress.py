#!/usr/bin/env python3
import argparse
import csv
from collections import defaultdict
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        rows = list(csv.DictReader(fh))
    return [row for row in rows if row.get("threads") and row.get("listeners")]


def wait_us(row: dict[str, str]) -> float:
    return float(row.get("avg_rtnl_mutex_wait_us", "0") or 0.0)


def write_plot_summary(path: Path, rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(
            [
                "listeners",
                "threads",
                "configured_count",
                "count_mode",
                "total_target_count",
                "route_count",
                "fib_rps",
                "avg_rtnl_mutex_wait_us",
                "out_dir",
            ]
        )
        for row in sorted(rows, key=lambda item: (int(item["listeners"]), int(item["threads"]))):
            writer.writerow(
                [
                    row["listeners"],
                    row["threads"],
                    row.get("configured_count", ""),
                    row.get("count_mode", ""),
                    row.get("total_target_count", ""),
                    row.get("route_count", ""),
                    row.get("fib_rps", ""),
                    f"{wait_us(row):.3f}",
                    row.get("out_dir", ""),
                ]
            )


def plot(rows: list[dict[str, str]], output: Path, title: str, y_scale: str) -> None:
    grouped: dict[int, list[dict[str, str]]] = defaultdict(list)
    for row in rows:
        grouped[int(row["listeners"])].append(row)

    colors = {
        0: "#0072b2",
        500: "#d55e00",
        1000: "#009e73",
        1500: "#9467bd",
    }
    markers = {
        0: "o",
        500: "s",
        1000: "^",
        1500: "D",
    }

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    fig, ax = plt.subplots(figsize=(6.8, 4.4), constrained_layout=True)

    for listeners in sorted(grouped):
        series = sorted(grouped[listeners], key=lambda row: int(row["threads"]))
        xs = [int(row["threads"]) for row in series]
        ys = [wait_us(row) for row in series]
        ax.plot(
            xs,
            ys,
            color=colors.get(listeners, "#333333"),
            marker=markers.get(listeners, "o"),
            linewidth=2.0 if len(xs) > 1 else 0.0,
            markersize=5,
            label=f"{listeners} listeners",
        )

    ax.set_title(title)
    ax.set_xlabel("Concurrent Injectors")
    ax.set_ylabel("Per-route Lock Wait (us)")
    ax.set_xticks([1, 500, 1000, 1500])
    ax.set_yscale(y_scale)
    ax.grid(True, which="major", alpha=0.25)
    ax.grid(True, which="minor", alpha=0.12)
    ax.legend(frameon=False, loc="upper left")

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot current lock-wait matrix progress.")
    parser.add_argument("--summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--plot-summary-out", default="")
    parser.add_argument(
        "--title",
        default="Lock Wait vs. Concurrent Injectors (Current Available Points)",
    )
    parser.add_argument(
        "--y-scale",
        choices=("log", "linear"),
        default="log",
        help="Y-axis scale for lock-wait values.",
    )
    args = parser.parse_args()

    rows = load_rows(Path(args.summary_csv))
    if not rows:
        raise SystemExit("No usable rows found in summary CSV")

    plot(rows, Path(args.output), args.title, args.y_scale)
    if args.plot_summary_out:
        write_plot_summary(Path(args.plot_summary_out), rows)


if __name__ == "__main__":
    main()
