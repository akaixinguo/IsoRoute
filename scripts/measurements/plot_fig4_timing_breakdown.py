#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def get_metric(row: dict[str, str], primary: str, legacy: str) -> float:
    value = row.get(primary, "")
    if value == "":
        value = row.get(legacy, "0")
    return float(value)


def write_plot_summary(path: Path, rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(
            [
                "listeners",
                "count",
                "threads",
                "batch",
                "target_comm",
                "funcs",
                "route_count",
                "fib_rps",
                "avg_rtnl_mutex_wait_us",
                "avg_fib_insert_alias_us",
                "avg_netlink_broadcast_us",
                "avg_selected_total_us",
                "netlink_share_pct_of_avg_selected",
                "out_dir",
            ]
        )
        for row in rows:
            avg_rtnl_mutex_wait_us = get_metric(row, "avg_rtnl_mutex_wait_us", "rtnl_mutex_wait_us")
            avg_fib_insert_alias_us = get_metric(row, "avg_fib_insert_alias_us", "fib_insert_alias_us")
            avg_netlink_broadcast_us = get_metric(row, "avg_netlink_broadcast_us", "netlink_broadcast_us")
            avg_selected_total_us = get_metric(row, "avg_selected_total_us", "selected_total_us")
            netlink_share = (avg_netlink_broadcast_us / avg_selected_total_us * 100.0) if avg_selected_total_us > 0 else 0.0
            writer.writerow(
                [
                    row["listeners"],
                    row.get("count", ""),
                    row.get("threads", ""),
                    row.get("batch", ""),
                    row.get("target_comm", ""),
                    row.get("funcs", ""),
                    row["route_count"],
                    row.get("fib_rps", ""),
                    f"{avg_rtnl_mutex_wait_us:.3f}",
                    f"{avg_fib_insert_alias_us:.3f}",
                    f"{avg_netlink_broadcast_us:.3f}",
                    f"{avg_selected_total_us:.3f}",
                    f"{netlink_share:.2f}",
                    row.get("out_dir", ""),
                ]
            )


def plot(rows: list[dict[str, str]], output: Path, title: str) -> None:
    labels = [str(int(row["listeners"])) for row in rows]
    xs = list(range(len(rows)))
    rtnl_mutex_wait = [get_metric(row, "avg_rtnl_mutex_wait_us", "rtnl_mutex_wait_us") for row in rows]
    fib_insert_alias = [get_metric(row, "avg_fib_insert_alias_us", "fib_insert_alias_us") for row in rows]
    netlink_broadcast = [get_metric(row, "avg_netlink_broadcast_us", "netlink_broadcast_us") for row in rows]

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    fig, ax = plt.subplots(figsize=(7.0, 4.0), constrained_layout=True)
    width = 0.72

    ax.bar(xs, rtnl_mutex_wait, width=width, color="#56b4e9", label="Avg RTNL mutex wait")
    ax.bar(xs, fib_insert_alias, width=width, bottom=rtnl_mutex_wait, color="#009e73", label="Avg fib_insert_alias")

    bottom_netlink = [a + b for a, b in zip(rtnl_mutex_wait, fib_insert_alias)]
    ax.bar(
        xs,
        netlink_broadcast,
        width=width,
        bottom=bottom_netlink,
        color="#d55e00",
        label="Avg netlink_broadcast_filtered",
    )

    ax.set_title(title)
    ax.set_xlabel("Idle Netlink Listeners")
    ax.set_ylabel("Average Per-route Time (us)")
    ax.set_xticks(xs)
    ax.set_xticklabels(labels)
    ax.margins(x=0.04)
    ax.grid(True, axis="y", alpha=0.25)
    ax.legend(frameon=False, loc="upper left")

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot Figure 4 timing breakdown.")
    parser.add_argument("--summary-csv", required=True, help="Input summary.csv from run_fig4_timing_breakdown.sh")
    parser.add_argument("--output", required=True, help="Output image path (.pdf or .png)")
    parser.add_argument("--plot-summary-out", default="", help="Optional plot summary CSV output path")
    parser.add_argument(
        "--title",
        default="Figure 4: Average Per-route Costs vs. Idle Listeners",
        help="Plot title",
    )
    args = parser.parse_args()

    rows = load_rows(Path(args.summary_csv))
    rows.sort(key=lambda row: int(row["listeners"]))
    plot(rows, Path(args.output), args.title)
    if args.plot_summary_out:
        write_plot_summary(Path(args.plot_summary_out), rows)


if __name__ == "__main__":
    main()
