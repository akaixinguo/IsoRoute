#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
from collections import defaultdict
from pathlib import Path


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Plot zebra dplane queue depth curves from dplane_samples.csv"
    )
    parser.add_argument("--samples-csv", required=True)
    parser.add_argument("--out-png", required=True)
    parser.add_argument("--title", default="")
    return parser.parse_args()


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open(newline="", encoding="utf-8") as fh:
        return list(csv.DictReader(fh))


def main() -> int:
    args = parse_args()
    rows = load_rows(Path(args.samples_csv).resolve())
    if not rows:
        raise SystemExit("samples csv is empty")

    per_node: dict[str, list[tuple[float, int]]] = defaultdict(list)
    per_time_sum: dict[float, int] = defaultdict(int)
    per_time_max: dict[float, int] = defaultdict(int)

    for row in rows:
        rel_ms = float(row["sample_rel_ms"])
        depth = int(row["route_update_queue_depth"])
        node = row["node"]
        per_node[node].append((rel_ms, depth))
        per_time_sum[rel_ms] += depth
        per_time_max[rel_ms] = max(per_time_max[rel_ms], depth)

    sorted_times = sorted(per_time_sum)
    xs = [value / 1000.0 for value in sorted_times]
    node_names = sorted(per_node)
    all_series = {node: sorted(per_node[node], key=lambda item: item[0]) for node in node_names}
    all_series["sum(queue_depth)"] = [(value / 1000.0, per_time_sum[value]) for value in sorted_times]
    all_series["max(queue_depth)"] = [(value / 1000.0, per_time_max[value]) for value in sorted_times]
    title = args.title or f"Zebra dplane queue depth: {Path(args.samples_csv).resolve().parent.name}"
    out_png = Path(args.out_png).resolve()
    out_png.parent.mkdir(parents=True, exist_ok=True)
    out_svg = out_png.with_suffix(".svg")

    width = 1400
    height = 920
    left = 90
    right = 40
    top = 70
    bottom = 60
    gap = 80
    plot_w = width - left - right
    plot_h = (height - top - bottom - gap) / 2
    top_y = top
    bottom_y = top + plot_h + gap
    max_x = max(xs) if xs else 1.0
    max_y_top = max((point[1] for node in node_names for point in all_series[node]), default=1)
    max_y_bottom = max(max(per_time_sum.values(), default=1), max(per_time_max.values(), default=1))

    colors = [
        "#1f77b4", "#ff7f0e", "#2ca02c", "#d62728",
        "#9467bd", "#8c564b", "#e377c2", "#7f7f7f",
        "#bcbd22", "#17becf",
    ]

    def sx(x: float) -> float:
        return left + (x / max_x) * plot_w if max_x > 0 else left

    def sy(y: float, section_top: float, section_height: float, max_y: float) -> float:
        if max_y <= 0:
            return section_top + section_height
        return section_top + section_height - (y / max_y) * section_height

    def polyline(points: list[tuple[float, float]], color: str) -> str:
        coords = " ".join(f"{sx(x):.1f},{y:.1f}" for x, y in points)
        return f'<polyline fill="none" stroke="{color}" stroke-width="2" points="{coords}" />'

    def circle(x: float, y: float, color: str) -> str:
        return f'<circle cx="{sx(x):.1f}" cy="{y:.1f}" r="3" fill="{color}" />'

    svg: list[str] = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}">',
        f'<rect width="{width}" height="{height}" fill="white" />',
        f'<text x="{width/2:.1f}" y="32" text-anchor="middle" font-size="22" font-family="sans-serif">{title}</text>',
    ]

    for section_top, max_y, ylabel in (
        (top_y, max_y_top, "Per-node queue depth"),
        (bottom_y, max_y_bottom, "Aggregate depth"),
    ):
        section_bottom = section_top + plot_h
        svg.append(f'<line x1="{left}" y1="{section_bottom}" x2="{left + plot_w}" y2="{section_bottom}" stroke="#333" />')
        svg.append(f'<line x1="{left}" y1="{section_top}" x2="{left}" y2="{section_bottom}" stroke="#333" />')
        for tick in range(6):
            value = (max_y / 5) * tick if max_y else tick
            y = sy(value, section_top, plot_h, max_y if max_y else 1)
            svg.append(f'<line x1="{left-5}" y1="{y:.1f}" x2="{left + plot_w}" y2="{y:.1f}" stroke="#ddd" />')
            svg.append(f'<text x="{left-10}" y="{y+4:.1f}" text-anchor="end" font-size="11" font-family="sans-serif">{int(round(value))}</text>')
        svg.append(
            f'<text x="22" y="{section_top + plot_h/2:.1f}" transform="rotate(-90 22,{section_top + plot_h/2:.1f})" '
            f'text-anchor="middle" font-size="14" font-family="sans-serif">{ylabel}</text>'
        )

    for tick in range(6):
        value = (max_x / 5) * tick if max_x else tick
        x = sx(value)
        svg.append(f'<line x1="{x:.1f}" y1="{top_y + plot_h}" x2="{x:.1f}" y2="{bottom_y + plot_h}" stroke="#eee" />')
        svg.append(f'<text x="{x:.1f}" y="{bottom_y + plot_h + 24:.1f}" text-anchor="middle" font-size="11" font-family="sans-serif">{value:.1f}</text>')
    svg.append(f'<text x="{left + plot_w/2:.1f}" y="{height-18}" text-anchor="middle" font-size="14" font-family="sans-serif">Seconds Since Fault Injection</text>')

    legend_x = left + plot_w - 260
    legend_y = 48
    for idx, node in enumerate(node_names):
        color = colors[idx % len(colors)]
        points = [(x, sy(y, top_y, plot_h, max_y_top)) for x, y in [(p[0] / 1000.0, p[1]) for p in all_series[node]]]
        svg.append(polyline(points, color))
        for x, y in points:
            svg.append(circle(x, y, color))
        ly = legend_y + idx * 18
        svg.append(f'<line x1="{legend_x}" y1="{ly}" x2="{legend_x + 18}" y2="{ly}" stroke="{color}" stroke-width="3" />')
        svg.append(f'<text x="{legend_x + 24}" y="{ly + 4}" font-size="12" font-family="sans-serif">{node}</text>')

    bottom_series = [
        ("sum(queue_depth)", "#000000"),
        ("max(queue_depth)", "#cc0000"),
    ]
    for name, color in bottom_series:
        points = [(x, sy(y, bottom_y, plot_h, max_y_bottom)) for x, y in all_series[name]]
        svg.append(polyline(points, color))
        for x, y in points:
            svg.append(circle(x, y, color))
    svg.append(f'<line x1="{left + 20}" y1="{bottom_y + 18}" x2="{left + 40}" y2="{bottom_y + 18}" stroke="#000000" stroke-width="3" />')
    svg.append(f'<text x="{left + 48}" y="{bottom_y + 22}" font-size="12" font-family="sans-serif">sum(queue_depth)</text>')
    svg.append(f'<line x1="{left + 180}" y1="{bottom_y + 18}" x2="{left + 200}" y2="{bottom_y + 18}" stroke="#cc0000" stroke-width="3" />')
    svg.append(f'<text x="{left + 208}" y="{bottom_y + 22}" font-size="12" font-family="sans-serif">max(queue_depth)</text>')

    svg.append("</svg>")
    out_svg.write_text("\n".join(svg) + "\n", encoding="utf-8")
    print(out_svg)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
