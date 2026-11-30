#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def load_csv(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def split_route_rows(rows: list[dict[str, str]]) -> tuple[list[dict[str, str]], list[dict[str, str]]]:
    injector_rows = [row for row in rows if row["experiment"] == "injector"]
    listener_rows = [row for row in rows if row["experiment"] == "listener"]
    injector_rows.sort(key=lambda row: int(row["threads"]))
    listener_rows.sort(key=lambda row: int(row["listeners"]))
    return injector_rows, listener_rows


def plot_single_ns(ax, rows: list[dict[str, str]]) -> None:
    fib_sizes = [int(row["fib_size"]) for row in rows]
    latency_us = [float(row["metric_mean_us"]) for row in rows]
    error_us = [float(row["metric_error_bar_us"]) for row in rows]

    ax.errorbar(
        fib_sizes,
        latency_us,
        yerr=error_us,
        color="#009e73",
        marker="o",
        linewidth=2.0,
        markersize=5,
        capsize=3,
    )
    ax.set_xscale("log")
    ax.set_title("(a) Single Namespace FIB Growth")
    ax.set_xlabel("FIB Size (routes)")
    ax.set_ylabel("Per-route Insertion Latency (us)")
    ax.grid(True, which="major", axis="both", alpha=0.25)


def plot_injector(ax, rows: list[dict[str, str]]) -> None:
    inj_x = [int(row["threads"]) for row in rows]
    inj_y = [float(row["fib_rps"]) for row in rows]
    inj_y_per = [float(row["per_injector_fib_rps"]) for row in rows]

    ax.plot(inj_x, inj_y, color="#0072b2", marker="o", linewidth=2.0, label="Aggregate Routes/s")
    ax.plot(
        inj_x,
        inj_y_per,
        color="#d55e00",
        marker="s",
        linewidth=1.8,
        linestyle="--",
        label="Per-injector Routes/s",
    )
    ax.set_title("(b) Parallel Injectors")
    ax.set_xlabel("Concurrent Injectors")
    ax.set_ylabel("Routes/s")
    ax.set_xscale("log", base=2)
    ax.set_xticks(inj_x)
    ax.set_xticklabels([str(x) for x in inj_x])
    ax.grid(True, axis="y", alpha=0.25)
    ax.legend(frameon=False, loc="upper right")


def plot_listener(ax, rows: list[dict[str, str]]) -> None:
    lis_x = [int(row["listeners"]) for row in rows]
    lis_y = [float(row["fib_rps"]) for row in rows]

    ax.plot(lis_x, lis_y, color="#cc79a7", marker="o", linewidth=2.0)
    ax.set_title("(c) Idle Listener Impact")
    ax.set_xlabel("Idle Netlink Listeners")
    ax.set_ylabel("Aggregate Routes/s")
    ax.set_xticks(lis_x)
    ax.grid(True, axis="y", alpha=0.25)


def shared_throughput_ylim(
    injector_rows: list[dict[str, str]],
    listener_rows: list[dict[str, str]],
) -> tuple[float, float]:
    values = [0.0]
    values.extend(float(row["fib_rps"]) for row in injector_rows)
    values.extend(float(row["per_injector_fib_rps"]) for row in injector_rows)
    values.extend(float(row["fib_rps"]) for row in listener_rows)
    ymax = max(values)
    return 0.0, ymax * 1.08


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot the three-panel root-cause isolation figure.")
    parser.add_argument("--fig3a-summary", required=True, help="Plot summary CSV from plot_fig3a_single_ns_fib_latency.py")
    parser.add_argument("--route-summary", required=True, help="CSV from route_injector_listener_bpftrace_throughput.csv")
    parser.add_argument("--output", required=True, help="Output image path (.pdf or .png)")
    parser.add_argument(
        "--title",
        default="Isolation Experiments That Expose the Shared-Kernel Bottleneck",
        help="Figure title",
    )
    args = parser.parse_args()

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 10,
            "axes.titlesize": 11,
            "legend.fontsize": 8,
        }
    )

    fig3a_rows = load_csv(Path(args.fig3a_summary))
    route_rows = load_csv(Path(args.route_summary))
    injector_rows, listener_rows = split_route_rows(route_rows)
    if not fig3a_rows:
        raise SystemExit("no Figure 3(a) rows found")
    if not injector_rows or not listener_rows:
        raise SystemExit("route summary is missing injector or listener rows")

    fig, axes = plt.subplots(1, 3, figsize=(14.5, 4.1), constrained_layout=True)
    plot_single_ns(axes[0], fig3a_rows)
    plot_injector(axes[1], injector_rows)
    plot_listener(axes[2], listener_rows)
    ymin, ymax = shared_throughput_ylim(injector_rows, listener_rows)
    axes[1].set_ylim(ymin, ymax)
    axes[2].set_ylim(ymin, ymax)
    if args.title:
        fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
