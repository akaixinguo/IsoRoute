#!/usr/bin/env python3
import argparse
import csv
from collections import defaultdict
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def as_float(row: dict[str, str], key: str) -> float:
    return float(row.get(key, "0") or 0.0)


def plot_selected_costs(ax, rows: list[dict[str, str]]) -> None:
    rows = sorted(rows, key=lambda row: int(row["listeners"]))
    listeners = [int(row["listeners"]) for row in rows]
    fib_vals = [as_float(row, "avg_fib_insert_alias_us") for row in rows]
    notify_vals = [as_float(row, "avg_netlink_broadcast_us") for row in rows]

    x = list(range(len(listeners)))
    width = 0.36
    ax.bar(
        [v - width / 2 for v in x],
        fib_vals,
        width=width,
        color="#009e73",
        label="FIB Update",
    )
    ax.bar(
        [v + width / 2 for v in x],
        notify_vals,
        width=width,
        color="#d55e00",
        label="Notification Scan",
    )
    ax.set_xticks(x)
    ax.set_xticklabels([str(v) for v in listeners])
    ax.set_xlabel("Idle Listeners")
    ax.set_ylabel("Per-route Hold-time Component (us)")
    ax.set_title("(a) Lock Hold Components")
    ax.grid(True, axis="y", alpha=0.25)
    ax.legend(frameon=False, loc="upper left", ncol=2)


def plot_lock_wait(ax, rows: list[dict[str, str]]) -> None:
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

    for listeners in sorted(grouped):
        series = sorted(grouped[listeners], key=lambda row: int(row["threads"]))
        xs = [int(row["threads"]) for row in series]
        ys = [as_float(row, "avg_rtnl_mutex_wait_us") for row in series]
        ax.plot(
            xs,
            ys,
            color=colors.get(listeners, "#333333"),
            marker=markers.get(listeners, "o"),
            linewidth=2.0,
            markersize=5,
            label=f"{listeners} listeners",
        )

    ax.set_xlabel("Concurrent Injectors")
    ax.set_ylabel("Per-route Lock Wait (us)")
    ax.set_title("(b) Lock Wait Amplification")
    ax.set_xticks([1, 500, 1000, 1500])
    ax.grid(True, axis="both", alpha=0.25)
    ax.legend(frameon=False, loc="upper left", ncol=2)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Combine Fig.4 selected costs and lock wait into two subplots."
    )
    parser.add_argument("--selected-costs-csv", required=True)
    parser.add_argument("--lock-wait-csv", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--title", default="")
    args = parser.parse_args()

    selected_rows = load_rows(Path(args.selected_costs_csv))
    lock_wait_rows = load_rows(Path(args.lock_wait_csv))
    if not selected_rows or not lock_wait_rows:
        raise SystemExit("Missing rows for combined figure inputs")

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )

    fig, axes = plt.subplots(2, 1, figsize=(7.2, 7.1), constrained_layout=True)
    plot_selected_costs(axes[0], selected_rows)
    plot_lock_wait(axes[1], lock_wait_rows)

    if args.title:
        fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
