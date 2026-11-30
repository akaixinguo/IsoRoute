#!/usr/bin/env python3
import argparse
import csv
import math
import statistics
from collections import defaultdict
from pathlib import Path

import matplotlib.pyplot as plt


SYSTEM_META = {
    "kernel": {"label": "Kernel", "color": "#d55e00", "marker": "o", "order": 0},
    "kernel_socket1": {"label": "Kernel", "color": "#d55e00", "marker": "o", "order": 0},
    "fibypass": {"label": "FIBypass", "color": "#0072b2", "marker": "s", "order": 1},
    "socket1_only": {"label": "FIBypass", "color": "#0072b2", "marker": "s", "order": 1},
}


def load_rows(paths: list[Path]) -> list[dict[str, str]]:
    rows: list[dict[str, str]] = []
    for path in paths:
        with path.open("r", encoding="utf-8", newline="") as fh:
            rows.extend(csv.DictReader(fh))
    return rows


def ci95(values: list[float]) -> float:
    if len(values) < 2:
        return 0.0
    std = statistics.stdev(values)
    return 1.96 * std / math.sqrt(len(values))


def summarize(rows: list[dict[str, str]]) -> list[dict[str, str]]:
    grouped: dict[tuple[str, int], list[float]] = defaultdict(list)
    for row in rows:
        try:
            system = row["system"].strip()
            cores = int(row["cores"])
            install_rps = float(row["install_rps"])
        except (KeyError, ValueError):
            continue
        if install_rps <= 0:
            continue
        grouped[(system, cores)].append(install_rps)

    baseline_by_system: dict[str, float] = {}
    summary: list[dict[str, str]] = []
    for system, cores in sorted(grouped, key=lambda item: (SYSTEM_META.get(item[0][0], {}).get("order", 99), item[0][0], item[0][1])):
        values = grouped[(system, cores)]
        mean_rps = statistics.mean(values)
        stddev_rps = statistics.stdev(values) if len(values) > 1 else 0.0
        ci95_rps = ci95(values)
        if system not in baseline_by_system:
            baseline_by_system[system] = mean_rps
        efficiency = mean_rps / (baseline_by_system[system] * cores) if baseline_by_system[system] > 0 else 0.0
        summary.append(
            {
                "system": system,
                "cores": str(cores),
                "runs": str(len(values)),
                "mean_rps": f"{mean_rps:.3f}",
                "mean_mrps": f"{mean_rps / 1e6:.6f}",
                "stddev_rps": f"{stddev_rps:.3f}",
                "stddev_mrps": f"{stddev_rps / 1e6:.6f}",
                "ci95_rps": f"{ci95_rps:.3f}",
                "ci95_mrps": f"{ci95_rps / 1e6:.6f}",
                "min_rps": f"{min(values):.3f}",
                "max_rps": f"{max(values):.3f}",
                "efficiency_vs_1c": f"{efficiency:.6f}",
            }
        )
    return summary


def write_summary(path: Path, rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(
            [
                "system",
                "cores",
                "runs",
                "mean_rps",
                "mean_mrps",
                "stddev_rps",
                "stddev_mrps",
                "ci95_rps",
                "ci95_mrps",
                "min_rps",
                "max_rps",
                "efficiency_vs_1c",
            ]
        )
        for row in rows:
            writer.writerow(
                [
                    row["system"],
                    row["cores"],
                    row["runs"],
                    row["mean_rps"],
                    row["mean_mrps"],
                    row["stddev_rps"],
                    row["stddev_mrps"],
                    row["ci95_rps"],
                    row["ci95_mrps"],
                    row["min_rps"],
                    row["max_rps"],
                    row["efficiency_vs_1c"],
                ]
            )


def plot(summary_rows: list[dict[str, str]], output: Path, title: str) -> None:
    grouped: dict[str, list[dict[str, str]]] = defaultdict(list)
    for row in summary_rows:
        grouped[row["system"]].append(row)

    ordered_systems = sorted(
        grouped,
        key=lambda system: (
            SYSTEM_META.get(system, {}).get("order", 99),
            system,
        ),
    )

    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    all_cores = sorted(
        {
            int(row["cores"])
            for rows in grouped.values()
            for row in rows
        }
    )
    x_positions = list(range(len(all_cores)))
    width = 0.36 if len(ordered_systems) >= 2 else 0.52

    fig, ax = plt.subplots(figsize=(6.2, 3.9), constrained_layout=True)

    for idx, system in enumerate(ordered_systems):
        meta = SYSTEM_META.get(
            system,
            {"label": system, "color": "#444444", "marker": "o", "order": 99},
        )
        rows = {int(row["cores"]): row for row in grouped[system]}
        mean_mrps = [float(rows[core]["mean_mrps"]) for core in all_cores]
        ci95_mrps = [float(rows[core]["ci95_mrps"]) for core in all_cores]
        offsets = [
            x + (idx - (len(ordered_systems) - 1) / 2.0) * width
            for x in x_positions
        ]
        ax.bar(
            offsets,
            mean_mrps,
            width=width,
            color=meta["color"],
            label=meta["label"],
            yerr=ci95_mrps,
            capsize=3,
            edgecolor="none",
        )

    ax.set_title(title)
    ax.set_xlabel("Cores / Parallel Workers")
    ax.set_ylabel("Throughput (Mroutes/s)")
    ax.set_xticks(x_positions, [str(core) for core in all_cores])
    ax.grid(True, axis="y", alpha=0.25)
    ax.legend(frameon=False, loc="best")

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot FIBypass vs kernel multi-core scaling for the paper.")
    parser.add_argument(
        "--raw-csv",
        action="append",
        required=True,
        help="Input raw CSV path. Pass multiple times to merge multiple systems.",
    )
    parser.add_argument("--output", required=True, help="Output figure path (.pdf or .png)")
    parser.add_argument(
        "--summary-out",
        default="",
        help="Optional aggregated summary CSV output path",
    )
    parser.add_argument(
        "--title",
        default="Figure 7: Multi-core Scaling",
        help="Figure title",
    )
    args = parser.parse_args()

    raw_paths = [Path(path) for path in args.raw_csv]
    rows = load_rows(raw_paths)
    summary_rows = summarize(rows)
    plot(summary_rows, Path(args.output), args.title)

    if args.summary_out:
        write_summary(Path(args.summary_out), summary_rows)


if __name__ == "__main__":
    main()
