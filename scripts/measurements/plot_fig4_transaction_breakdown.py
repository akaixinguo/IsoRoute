#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        rows = list(csv.DictReader(fh))
    rows.sort(key=lambda row: int(row["listeners"]))
    return rows


def value(row: dict[str, str], key: str) -> float:
    return float(row.get(key, "0") or 0.0)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Plot per-transaction route update time decomposition."
    )
    parser.add_argument("--summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--title", default="")
    args = parser.parse_args()

    rows = load_rows(Path(args.summary_csv))
    if not rows:
        raise SystemExit("No rows found in summary csv")

    labels = [f"{int(row['listeners'])} listeners" for row in rows]
    wait_vals = [value(row, "avg_rtnl_mutex_wait_us") for row in rows]
    fib_vals = [value(row, "avg_fib_insert_alias_us") for row in rows]
    notify_vals = [value(row, "avg_netlink_broadcast_us") for row in rows]

    x = list(range(len(labels)))
    width = 0.62

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )
    fig, ax = plt.subplots(figsize=(5.8, 4.2), constrained_layout=True)
    ax.bar(x, wait_vals, width=width, color="#56b4e9", label="Lock Acquire Wait")
    ax.bar(x, fib_vals, width=width, bottom=wait_vals, color="#009e73", label="FIB Update")
    bottom = [a + b for a, b in zip(wait_vals, fib_vals)]
    ax.bar(
        x,
        notify_vals,
        width=width,
        bottom=bottom,
        color="#d55e00",
        label="Notification Scan",
    )
    ax.set_xticks(x)
    ax.set_xticklabels(labels)
    ax.set_ylabel("Per-route Time (us)")
    ax.set_xlabel("Idle Netlink Listeners at 32 Injectors")
    ax.set_title("Fig. 4: Per-transaction Time Decomposition")
    ax.grid(True, axis="y", alpha=0.25)
    ax.legend(frameon=False, loc="upper left")

    total0 = wait_vals[0] + fib_vals[0] + notify_vals[0]
    total1 = wait_vals[-1] + fib_vals[-1] + notify_vals[-1]
    hold0 = fib_vals[0] + notify_vals[0]
    hold1 = fib_vals[-1] + notify_vals[-1]
    ax.text(
        0.98,
        0.95,
        f"Hold: {hold0:.1f} -> {hold1:.1f} us\n"
        f"Wait: {wait_vals[0]:.1f} -> {wait_vals[-1]:.1f} us\n"
        f"Total: {total0:.1f} -> {total1:.1f} us",
        transform=ax.transAxes,
        ha="right",
        va="top",
        fontsize=9,
        bbox={"boxstyle": "round,pad=0.25", "facecolor": "white", "alpha": 0.8, "edgecolor": "#cccccc"},
    )

    ax.annotate(
        f"Hold = {hold0:.1f} us",
        xy=(0, total0),
        xytext=(-0.05, total0 + max(total0, total1) * 0.08),
        textcoords="data",
        arrowprops={"arrowstyle": "->", "color": "#444444", "lw": 1.0},
        fontsize=8.5,
        ha="center",
    )
    ax.annotate(
        f"Hold = {hold1:.1f} us\nNotification dominates",
        xy=(1, total1),
        xytext=(1.02, total1 - max(total0, total1) * 0.22),
        textcoords="data",
        arrowprops={"arrowstyle": "->", "color": "#444444", "lw": 1.0},
        fontsize=8.5,
        ha="left",
    )
    ax.text(
        0.5,
        0.63,
        "Longer hold time is amplified into larger wait time",
        transform=ax.transAxes,
        ha="center",
        va="center",
        fontsize=9,
    )

    if args.title:
        fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
