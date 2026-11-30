#!/usr/bin/env python3
import argparse
import csv
import math
from pathlib import Path

import matplotlib.pyplot as plt


def load_runs(paths: list[Path], value_key: str) -> dict[int, list[float]]:
    series: dict[int, list[float]] = {}
    for path in paths:
        with path.open("r", encoding="utf-8", newline="") as fh:
            reader = csv.DictReader(fh)
            for row in reader:
                size = int(row["size"])
                value = row.get(value_key, "")
                if not value:
                    continue
                value_f = float(value)
                if value_f <= 0:
                    continue
                series.setdefault(size, []).append(value_f)
    return series


def summarize(series: dict[int, list[float]]) -> tuple[list[int], list[float], list[float]]:
    xs = sorted(series)
    means: list[float] = []
    cis: list[float] = []
    for x in xs:
        vals = series[x]
        mean = sum(vals) / len(vals)
        means.append(mean)
        if len(vals) < 2:
            cis.append(0.0)
            continue
        variance = sum((v - mean) ** 2 for v in vals) / (len(vals) - 1)
        std = math.sqrt(variance)
        cis.append(1.96 * std / math.sqrt(len(vals)))
    return xs, means, cis


def write_summary(path: Path, kernel: dict[int, list[float]], fibypass: dict[int, list[float]]) -> None:
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(
            ["system", "size", "runs", "mean_rps", "ci95_rps", "min_rps", "max_rps"]
        )
        for label, data in (("kernel", kernel), ("fibypass", fibypass)):
            xs, means, cis = summarize(data)
            mean_map = {x: m for x, m in zip(xs, means)}
            ci_map = {x: c for x, c in zip(xs, cis)}
            for x in xs:
                vals = data[x]
                writer.writerow(
                    [
                        label,
                        x,
                        len(vals),
                        f"{mean_map[x]:.2f}",
                        f"{ci_map[x]:.2f}",
                        f"{min(vals):.2f}",
                        f"{max(vals):.2f}",
                    ]
                )


def plot_series(ax, label: str, color: str, marker: str, series: dict[int, list[float]]) -> None:
    xs, means, cis = summarize(series)
    ax.errorbar(
        xs,
        means,
        yerr=cis,
        label=label,
        color=color,
        marker=marker,
        markersize=5,
        linewidth=2.0,
        elinewidth=1.2,
        capsize=3,
    )


def parse_path_list(raw: str) -> list[Path]:
    return [Path(item) for item in raw.split(",") if item.strip()]


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot kernel vs FIBypass scale sweep throughput.")
    parser.add_argument(
        "--kernel-runs",
        required=True,
        help="Comma-separated kernel runs.csv paths",
    )
    parser.add_argument(
        "--fibypass-runs",
        required=True,
        help="Comma-separated FIBypass runs.csv paths",
    )
    parser.add_argument(
        "--kernel-key",
        default="fib_rps",
        help="Kernel throughput column to plot (default: fib_rps)",
    )
    parser.add_argument(
        "--fibypass-key",
        default="ebpf_rps",
        help="FIBypass throughput column to plot (default: ebpf_rps)",
    )
    parser.add_argument("--output", required=True, help="Output image path (.pdf or .png)")
    parser.add_argument(
        "--summary-out",
        default="",
        help="Optional merged summary CSV output path",
    )
    parser.add_argument(
        "--title",
        default="Route Installation Throughput vs. Emulation Scale",
        help="Plot title",
    )
    parser.add_argument(
        "--ylabel",
        default="Routes/s",
        help="Y-axis label",
    )
    args = parser.parse_args()

    kernel_runs = parse_path_list(args.kernel_runs)
    fibypass_runs = parse_path_list(args.fibypass_runs)
    output = Path(args.output)

    kernel = load_runs(kernel_runs, args.kernel_key)
    fibypass = load_runs(fibypass_runs, args.fibypass_key)

    plt.rcParams.update(
        {
            "font.size": 11,
            "axes.labelsize": 12,
            "axes.titlesize": 13,
            "legend.fontsize": 10,
        }
    )

    fig, ax = plt.subplots(figsize=(7.2, 4.2), constrained_layout=True)
    plot_series(ax, "Kernel", "#d55e00", "o", kernel)
    plot_series(ax, "FIBypass", "#0072b2", "s", fibypass)

    ax.axvline(1584, color="#666666", linestyle="--", linewidth=1.2)
    ax.text(1584 + 18, ax.get_ylim()[1] * 0.97, "Starlink Gen1", color="#555555", va="top")

    ax.set_title(args.title)
    ax.set_xlabel("Number of Containers")
    ax.set_ylabel(args.ylabel)
    ax.grid(True, axis="y", alpha=0.25)
    ax.legend(frameon=False, loc="best")

    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)

    if args.summary_out:
        write_summary(Path(args.summary_out), kernel, fibypass)


if __name__ == "__main__":
    main()
