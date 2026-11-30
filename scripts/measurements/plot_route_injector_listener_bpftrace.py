#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path

import matplotlib.pyplot as plt


def read_meta(path: Path) -> dict[str, str]:
    data: dict[str, str] = {}
    with path.open("r", encoding="utf-8", newline="") as fh:
        reader = csv.reader(fh)
        header = next(reader, None)
        if header != ["key", "value"]:
            raise ValueError(f"unexpected meta header in {path}: {header}")
        for row in reader:
            if len(row) != 2:
                continue
            data[row[0]] = row[1]
    return data


def load_injector_series(root: Path) -> list[dict[str, float]]:
    rows: list[dict[str, float]] = []
    for meta in sorted((root / "injector").glob("t*/meta.csv")):
        data = read_meta(meta)
        threads = int(data["threads"])
        fib_rps = float(data["fib_rps"])
        rows.append(
            {
                "threads": float(threads),
                "fib_rps": fib_rps,
                "per_injector_fib_rps": fib_rps / threads,
                "fib_window_s": float(data["fib_window_s"]),
                "elapsed_s": float(data["elapsed_s"]),
                "count": float(data["count"]),
                "batch": float(data["batch"]),
                "listeners": float(data["listeners"]),
            }
        )
    rows.sort(key=lambda item: item["threads"])
    return rows


def load_listener_series(root: Path) -> list[dict[str, float]]:
    rows: list[dict[str, float]] = []
    for meta in sorted((root / "listener").glob("l*/meta.csv")):
        data = read_meta(meta)
        listeners = int(data["listeners"])
        fib_rps = float(data["fib_rps"])
        rows.append(
            {
                "listeners": float(listeners),
                "fib_rps": fib_rps,
                "fib_window_s": float(data["fib_window_s"]),
                "elapsed_s": float(data["elapsed_s"]),
                "count": float(data["count"]),
                "batch": float(data["batch"]),
                "threads": float(data["threads"]),
            }
        )
    rows.sort(key=lambda item: item["listeners"])
    return rows


def write_summary_csv(path: Path, injector_rows: list[dict[str, float]], listener_rows: list[dict[str, float]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    baseline_injector = injector_rows[0]["fib_rps"] if injector_rows else 0.0
    baseline_listener = listener_rows[0]["fib_rps"] if listener_rows else 0.0
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh)
        writer.writerow(
            [
                "experiment",
                "x_value",
                "threads",
                "listeners",
                "count",
                "batch",
                "fib_rps",
                "per_injector_fib_rps",
                "fib_window_s",
                "elapsed_s",
                "throughput_vs_first_pct",
            ]
        )
        for row in injector_rows:
            writer.writerow(
                [
                    "injector",
                    int(row["threads"]),
                    int(row["threads"]),
                    int(row["listeners"]),
                    int(row["count"]),
                    int(row["batch"]),
                    f'{row["fib_rps"]:.2f}',
                    f'{row["per_injector_fib_rps"]:.2f}',
                    f'{row["fib_window_s"]:.6f}',
                    f'{row["elapsed_s"]:.6f}',
                    f'{(row["fib_rps"] / baseline_injector * 100.0) if baseline_injector else 0.0:.2f}',
                ]
            )
        for row in listener_rows:
            writer.writerow(
                [
                    "listener",
                    int(row["listeners"]),
                    int(row["threads"]),
                    int(row["listeners"]),
                    int(row["count"]),
                    int(row["batch"]),
                    f'{row["fib_rps"]:.2f}',
                    "",
                    f'{row["fib_window_s"]:.6f}',
                    f'{row["elapsed_s"]:.6f}',
                    f'{(row["fib_rps"] / baseline_listener * 100.0) if baseline_listener else 0.0:.2f}',
                ]
            )


def write_summary_markdown(path: Path, injector_rows: list[dict[str, float]], listener_rows: list[dict[str, float]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    baseline_injector = injector_rows[0]["fib_rps"] if injector_rows else 0.0
    baseline_listener = listener_rows[0]["fib_rps"] if listener_rows else 0.0
    listener_baseline_label = (
        f"l{int(listener_rows[0]['listeners'])}" if listener_rows else "baseline"
    )
    lines = [
        "# Route Injector / Listener bpftrace Summary",
        "",
        "## Injector Baseline",
        "",
        "| Threads | Batch | fib_rps | Per-injector fib_rps | Window (s) | vs t1 |",
        "| ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for row in injector_rows:
        pct = (row["fib_rps"] / baseline_injector * 100.0) if baseline_injector else 0.0
        lines.append(
            f"| {int(row['threads'])} | {int(row['batch'])} | {row['fib_rps']:.2f} | "
            f"{row['per_injector_fib_rps']:.2f} | {row['fib_window_s']:.6f} | {pct:.2f}% |"
        )

    lines.extend(
        [
            "",
            "## Listener Sweep",
            "",
            f"| Listeners | Batch | fib_rps | Window (s) | vs {listener_baseline_label} |",
            "| ---: | ---: | ---: | ---: | ---: |",
        ]
    )
    for row in listener_rows:
        pct = (row["fib_rps"] / baseline_listener * 100.0) if baseline_listener else 0.0
        lines.append(
            f"| {int(row['listeners'])} | {int(row['batch'])} | {row['fib_rps']:.2f} | "
            f"{row['fib_window_s']:.6f} | {pct:.2f}% |"
        )

    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def plot_figure(
    output: Path,
    injector_rows: list[dict[str, float]],
    listener_rows: list[dict[str, float]],
    title: str,
) -> None:
    plt.rcParams.update(
        {
            "font.size": 10,
            "axes.labelsize": 11,
            "axes.titlesize": 12,
            "legend.fontsize": 9,
        }
    )

    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(10.2, 4.0), constrained_layout=True)

    inj_x = [int(row["threads"]) for row in injector_rows]
    inj_y = [row["fib_rps"] for row in injector_rows]
    inj_y_per = [row["per_injector_fib_rps"] for row in injector_rows]

    ax1.plot(inj_x, inj_y, color="#0072b2", marker="o", linewidth=2.0, label="Aggregate fib_rps")
    ax1.set_title("(a) Parallel Injector (batch=1)")
    ax1.set_xlabel("Concurrent Injectors")
    ax1.set_ylabel("Aggregate bpftrace Routes/s")
    ax1.set_xscale("log", base=2)
    ax1.set_xticks(inj_x)
    ax1.set_xticklabels([str(x) for x in inj_x])
    ax1.grid(True, axis="y", alpha=0.25)

    ax1b = ax1.twinx()
    ax1b.plot(
        inj_x,
        inj_y_per,
        color="#d55e00",
        marker="s",
        linewidth=1.8,
        linestyle="--",
        label="Per-injector fib_rps",
    )
    ax1b.set_ylabel("Per-injector bpftrace Routes/s")

    lines1, labels1 = ax1.get_legend_handles_labels()
    lines2, labels2 = ax1b.get_legend_handles_labels()
    ax1.legend(lines1 + lines2, labels1 + labels2, frameon=False, loc="upper right")

    lis_x = [int(row["listeners"]) for row in listener_rows]
    lis_y = [row["fib_rps"] for row in listener_rows]

    ax2.plot(lis_x, lis_y, color="#009e73", marker="o", linewidth=2.0)
    ax2.set_title("(b) Idle Listener Impact (batch=64)")
    ax2.set_xlabel("Idle Netlink Listeners")
    ax2.set_ylabel("Aggregate bpftrace Routes/s")
    ax2.grid(True, axis="y", alpha=0.25)
    ax2.set_xticks(lis_x)

    fig.suptitle(title)
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=300)


def main() -> None:
    parser = argparse.ArgumentParser(description="Plot route injector/listener bpftrace benchmark results.")
    parser.add_argument("--input-root", required=True, help="Suite output root directory")
    parser.add_argument("--output", required=True, help="Output image path (.pdf or .png)")
    parser.add_argument("--summary-out", default="", help="Optional summary CSV output path")
    parser.add_argument("--table-out", default="", help="Optional markdown table output path")
    parser.add_argument(
        "--title",
        default="Route Injector and Listener Throughput (bpftrace)",
        help="Figure title",
    )
    args = parser.parse_args()

    input_root = Path(args.input_root)
    injector_rows = load_injector_series(input_root)
    listener_rows = load_listener_series(input_root)
    if not injector_rows:
        raise SystemExit("no injector meta.csv files found")
    if not listener_rows:
        raise SystemExit("no listener meta.csv files found")

    plot_figure(Path(args.output), injector_rows, listener_rows, args.title)
    if args.summary_out:
        write_summary_csv(Path(args.summary_out), injector_rows, listener_rows)
    if args.table_out:
        write_summary_markdown(Path(args.table_out), injector_rows, listener_rows)


if __name__ == "__main__":
    main()
