#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def metric(row: dict[str, str], *keys: str) -> float:
    for key in keys:
        if key in row and row[key] != "":
            return float(row[key])
    return 0.0


def plot_breakdown(ax, rows: list[dict[str, str]], x_key: str, xlabel: str, title: str) -> None:
    xs = [str(int(row[x_key])) for row in rows]
    pos = list(range(len(rows)))
    rtnl_wait = [metric(row, "avg_rtnl_mutex_wait_us", "rtnl_mutex_wait_us") for row in rows]
    fib_update = [metric(row, "avg_fib_insert_alias_us", "fib_insert_alias_us") for row in rows]
    notify = [metric(row, "avg_netlink_broadcast_us", "netlink_broadcast_us") for row in rows]

    width = 0.72
    ax.bar(pos, rtnl_wait, width=width, color="#56b4e9", label="RTNL mutex wait")
    ax.bar(pos, fib_update, width=width, bottom=rtnl_wait, color="#009e73", label="FIB update")
    bottom = [a + b for a, b in zip(rtnl_wait, fib_update)]
    ax.bar(pos, notify, width=width, bottom=bottom, color="#d55e00", label="netlink_broadcast_filtered")

    ax.set_title(title)
    ax.set_xlabel(xlabel)
    ax.set_ylabel("Average Per-route Time (us)")
    ax.set_xticks(pos)
    ax.set_xticklabels(xs)
    ax.grid(True, axis="y", alpha=0.25)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot dual breakdown for injector and listener scaling.")
    parser.add_argument("--injector-summary-csv", required=True)
    parser.add_argument("--listener-summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--title", default="")
    args = parser.parse_args()

    injector_rows = load_rows(Path(args.injector_summary_csv))
    injector_rows.sort(key=lambda row: int(row["threads"]))
    listener_rows = load_rows(Path(args.listener_summary_csv))
    listener_rows.sort(key=lambda row: int(row["listeners"]))

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )

    fig, axes = plt.subplots(1, 2, figsize=(12.0, 4.1), constrained_layout=True)
    plot_breakdown(axes[0], injector_rows, "threads", "Concurrent Injectors", "(a) Injector Concurrency Breakdown")
    plot_breakdown(axes[1], listener_rows, "listeners", "Idle Netlink Listeners", "(b) Idle Listener Breakdown")

    ymax = 0.0
    for rows in (injector_rows, listener_rows):
        for row in rows:
            total = (
                metric(row, "avg_rtnl_mutex_wait_us", "rtnl_mutex_wait_us")
                + metric(row, "avg_fib_insert_alias_us", "fib_insert_alias_us")
                + metric(row, "avg_netlink_broadcast_us", "netlink_broadcast_us")
            )
            ymax = max(ymax, total)
    ymax *= 1.08
    axes[0].set_ylim(0.0, ymax)
    axes[1].set_ylim(0.0, ymax)
    axes[0].legend(frameon=False, loc="upper left")
    if args.title:
        fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
