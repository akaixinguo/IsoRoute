#!/usr/bin/env python3
import argparse
import csv
import re
from pathlib import Path

import matplotlib.pyplot as plt


OUT_DIR_RE = re.compile(r"/l(?P<listeners>\d+)/t(?P<threads>\d+)$")


def normalize_row(row: dict[str, str]) -> dict[str, str]:
    normalized = dict(row)
    out_dir = row.get("out_dir", "")
    match = OUT_DIR_RE.search(out_dir)
    if match:
        # The root summary currently writes the first three columns with the
        # wrong header order. Recover the true sweep coordinates from out_dir.
        normalized["listeners"] = match.group("listeners")
        normalized["threads"] = match.group("threads")
    return normalized


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        rows = [normalize_row(row) for row in csv.DictReader(fh)]
    rows = [row for row in rows if row.get("listeners") and row.get("out_dir")]
    rows.sort(key=lambda row: int(row["listeners"]))
    return rows


def value(row: dict[str, str], key: str) -> float:
    return float(row.get(key, "0") or 0.0)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Plot Fig.4 as fixed-32 injector listener sweep."
    )
    parser.add_argument("--summary-csv", required=True)
    parser.add_argument("--injector-summary-csv", default="")
    parser.add_argument("--output", required=True)
    parser.add_argument("--title", default="")
    args = parser.parse_args()

    rows = load_rows(Path(args.summary_csv))
    if not rows:
        raise SystemExit("No rows found in summary csv")

    listeners = [int(row["listeners"]) for row in rows]
    fib_vals = [value(row, "avg_fib_insert_alias_us") for row in rows]
    notify_vals = [value(row, "avg_netlink_broadcast_us") for row in rows]
    wait_vals = [value(row, "avg_rtnl_mutex_wait_us") for row in rows]

    injector_rows: list[dict[str, str]] = []
    if args.injector_summary_csv:
        injector_rows = load_rows(Path(args.injector_summary_csv))
        injector_rows.sort(key=lambda row: int(row["threads"]))

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 11,
            "legend.fontsize": 9,
        }
    )
    fig, axes = plt.subplots(2, 1, figsize=(6.4, 5.9), sharex=True, constrained_layout=True)

    axes[0].plot(
        listeners,
        fib_vals,
        color="#009e73",
        marker="o",
        linewidth=2.0,
        markersize=5,
        label="FIB Update",
    )
    axes[0].plot(
        listeners,
        notify_vals,
        color="#d55e00",
        marker="s",
        linewidth=2.0,
        markersize=5,
        label="Notification Scan",
    )
    axes[0].set_ylabel("Per-route Hold-time Component (us)")
    axes[0].set_title("(a) Lock Hold Components at 32 Injectors")
    axes[0].grid(True, alpha=0.25)
    axes[0].legend(frameon=False, loc="upper left")

    axes[1].plot(
        listeners,
        wait_vals,
        color="#56b4e9",
        marker="o",
        linewidth=2.0,
        markersize=5,
        label="32 Injectors, Sweep Listeners",
    )
    if injector_rows:
        injector_threads = [int(row["threads"]) for row in injector_rows]
        injector_wait_vals = [value(row, "avg_rtnl_mutex_wait_us") for row in injector_rows]
        axes[1].plot(
            injector_threads,
            injector_wait_vals,
            color="#9467bd",
            marker="^",
            linewidth=2.0,
            markersize=5,
            linestyle="--",
            label="0 Listeners, Sweep Injectors",
        )
    axes[1].set_ylabel("Per-route Lock Wait (us)")
    axes[1].set_xlabel("Idle Listeners or Concurrent Injectors")
    axes[1].set_title("(b) Queuing Amplification at 32 Injectors")
    axes[1].grid(True, alpha=0.25)
    axes[1].legend(frameon=False, loc="upper left")

    if args.title:
        fig.suptitle(args.title)

    output = Path(args.output)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


if __name__ == "__main__":
    main()
