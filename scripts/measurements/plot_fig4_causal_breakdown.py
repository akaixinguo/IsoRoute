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
        description="Plot causal breakdown: hold-time root cause vs wait-time amplification."
    )
    parser.add_argument("--summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--title", default="")
    args = parser.parse_args()

    rows = load_rows(Path(args.summary_csv))
    if not rows:
        raise SystemExit("No rows found in summary csv")

    labels = [str(int(row["listeners"])) for row in rows]
    wait_abs = [value(row, "avg_rtnl_mutex_wait_us") for row in rows]
    fib_abs = [value(row, "avg_fib_insert_alias_us") for row in rows]
    notify_abs = [value(row, "avg_netlink_broadcast_us") for row in rows]

    wait0, fib0, notify0 = wait_abs[0], fib_abs[0], notify_abs[0]
    wait_add = [max(v - wait0, 0.0) for v in wait_abs]
    fib_add = [max(v - fib0, 0.0) for v in fib_abs]
    notify_add = [max(v - notify0, 0.0) for v in notify_abs]

    x = list(range(len(labels)))
    width = 0.72

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )
    fig, axes = plt.subplots(2, 1, figsize=(6.2, 5.8), sharex=True, constrained_layout=True)

    axes[0].bar(x, fib_add, width=width, color="#009e73", label="FIB update")
    axes[0].bar(
        x,
        notify_add,
        width=width,
        bottom=fib_add,
        color="#d55e00",
        label="netlink_broadcast_filtered",
    )
    axes[0].set_ylabel("Added Lock Hold Time (us)")
    axes[0].set_title("(a) Root Cause")
    axes[0].grid(True, axis="y", alpha=0.25)
    axes[0].legend(frameon=False, loc="upper left")
    axes[0].text(
        0.98,
        0.92,
        "Longer critical section\ncaused by listener scan",
        transform=axes[0].transAxes,
        ha="right",
        va="top",
        fontsize=9,
        bbox={"boxstyle": "round,pad=0.25", "facecolor": "white", "alpha": 0.75, "edgecolor": "#cccccc"},
    )

    axes[1].bar(x, wait_add, width=width, color="#56b4e9", label="RTNL mutex wait")
    axes[1].set_ylabel("Added Lock Wait Time (us)")
    axes[1].set_xlabel("Idle Netlink Listeners (32 Injectors)")
    axes[1].set_title("(b) Amplified by Queuing")
    axes[1].grid(True, axis="y", alpha=0.25)
    axes[1].text(
        0.98,
        0.92,
        "Modest hold-time growth\nbecomes much larger wait-time growth",
        transform=axes[1].transAxes,
        ha="right",
        va="top",
        fontsize=9,
        bbox={"boxstyle": "round,pad=0.25", "facecolor": "white", "alpha": 0.75, "edgecolor": "#cccccc"},
    )

    axes[1].set_xticks(x)
    axes[1].set_xticklabels(labels)

    if args.title:
        fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
