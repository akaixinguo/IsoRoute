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


def to_float(row: dict[str, str], key: str) -> float:
    return float(row.get(key, "0") or 0.0)


def plot_stack(ax, labels, wait_vals, fib_vals, nl_vals, title: str, xlabel: str) -> None:
    x = list(range(len(labels)))
    width = 0.72
    ax.bar(x, wait_vals, width=width, color="#56b4e9", label="RTNL mutex wait")
    ax.bar(x, fib_vals, width=width, bottom=wait_vals, color="#009e73", label="FIB update")
    bottom = [a + b for a, b in zip(wait_vals, fib_vals)]
    ax.bar(
        x,
        nl_vals,
        width=width,
        bottom=bottom,
        color="#d55e00",
        label="netlink_broadcast_filtered",
    )
    ax.set_xticks(x)
    ax.set_xticklabels(labels)
    ax.set_title(title)
    ax.set_xlabel(xlabel)
    ax.set_ylabel("Added Per-route Time vs. Baseline (us)")
    ax.grid(True, axis="y", alpha=0.25)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot Fig4 to emphasize listener-dominated in-critical-section work.")
    parser.add_argument("--concurrent-summary-csv", required=True)
    parser.add_argument("--listener-summary-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--title", default="")
    args = parser.parse_args()

    concurrent_rows = load_rows(Path(args.concurrent_summary_csv))
    listener_rows = load_rows(Path(args.listener_summary_csv))

    c_labels = [str(int(row["listeners"])) for row in concurrent_rows]
    c_wait_abs = [to_float(row, "avg_rtnl_mutex_wait_us") for row in concurrent_rows]
    c_fib_abs = [to_float(row, "avg_fib_insert_alias_us") for row in concurrent_rows]
    c_nl_abs = [to_float(row, "avg_netlink_broadcast_us") for row in concurrent_rows]
    c_wait0, c_fib0, c_nl0 = c_wait_abs[0], c_fib_abs[0], c_nl_abs[0]
    c_wait = [max(v - c_wait0, 0.0) for v in c_wait_abs]
    c_fib = [max(v - c_fib0, 0.0) for v in c_fib_abs]
    c_nl = [max(v - c_nl0, 0.0) for v in c_nl_abs]

    l_labels = [str(int(row["listeners"])) for row in listener_rows]
    l_wait_abs = [to_float(row, "avg_rtnl_mutex_wait_us") for row in listener_rows]
    l_fib_abs = [to_float(row, "avg_fib_insert_alias_us") for row in listener_rows]
    l_nl_abs = [to_float(row, "avg_netlink_broadcast_us") for row in listener_rows]
    l_wait0, l_fib0, l_nl0 = l_wait_abs[0], l_fib_abs[0], l_nl_abs[0]
    l_wait = [max(v - l_wait0, 0.0) for v in l_wait_abs]
    l_fib = [max(v - l_fib0, 0.0) for v in l_fib_abs]
    l_nl = [max(v - l_nl0, 0.0) for v in l_nl_abs]

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )
    fig, axes = plt.subplots(1, 2, figsize=(12.0, 4.2), constrained_layout=True)
    plot_stack(
        axes[0],
        c_labels,
        c_wait,
        c_fib,
        c_nl,
        "(a) Added Cost at 32 Injectors",
        "Idle Netlink Listeners",
    )
    plot_stack(
        axes[1],
        l_labels,
        l_wait,
        l_fib,
        l_nl,
        "(b) Added Cost at 1 Injector",
        "Idle Netlink Listeners",
    )
    ymax = max(
        max(a + b + c for a, b, c in zip(c_wait, c_fib, c_nl)),
        max(a + b + c for a, b, c in zip(l_wait, l_fib, l_nl)),
    )
    axes[0].set_ylim(0.0, ymax * 1.08)
    axes[1].set_ylim(0.0, ymax * 1.08)
    axes[0].legend(frameon=False, loc="upper left")
    if args.title:
        fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
