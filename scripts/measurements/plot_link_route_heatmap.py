#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import math
from pathlib import Path


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Render per-node link route delta heatmaps as SVG."
    )
    p.add_argument("--per-node", required=True, help="Path to per_node.csv")
    p.add_argument("--meta", required=True, help="Path to meta.env")
    p.add_argument("--output", required=True, help="Path to output SVG")
    return p.parse_args()


def read_meta(path: Path) -> dict[str, str]:
    meta: dict[str, str] = {}
    with path.open("r", encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.strip()
            if not line or "=" not in line:
                continue
            k, v = line.split("=", 1)
            meta[k] = v
    return meta


def parse_fault_nodes(meta: dict[str, str]) -> tuple[set[tuple[int, int]], str]:
    title_hint = ""
    raw_fault_nodes = meta.get("fault_nodes", "").strip()
    if raw_fault_nodes:
        nodes = [x.strip() for x in raw_fault_nodes.split(",") if x.strip()]
        title_hint = meta.get("links", raw_fault_nodes)
        return {parse_node(n) for n in nodes}, title_hint

    node_a = meta.get("node_a", "").strip()
    node_b = meta.get("node_b", "").strip()
    nodes = [n for n in (node_a, node_b) if n]
    if nodes:
        title_hint = f"{node_a} <-> {node_b}"
        return {parse_node(n) for n in nodes}, title_hint

    return set(), ""


def parse_node(node: str) -> tuple[int, int]:
    body = node[1:] if node.startswith("S") else node
    plane_s, sat_s = body.split("_", 1)
    return int(plane_s), int(sat_s)


def read_per_node(path: Path) -> dict[str, dict[tuple[int, int], int]]:
    phases: dict[str, dict[tuple[int, int], int]] = {}
    with path.open("r", encoding="utf-8", errors="replace", newline="") as f:
        for row in csv.DictReader(f):
            phase = row["phase"]
            node = row["node"]
            total = int(row["total"])
            plane, sat = parse_node(node)
            phases.setdefault(phase, {})[(plane, sat)] = total
    return phases


def color_for(value: int, vmax: int) -> str:
    if value <= 0 or vmax <= 0:
        return "#f7f7f7"
    ratio = value / float(vmax)
    ratio = max(0.0, min(1.0, ratio))

    # White-yellow-red ramp.
    if ratio < 0.5:
        t = ratio / 0.5
        r = 255
        g = int(round(247 - (247 - 186) * t))
        b = int(round(247 - (247 - 50) * t))
    else:
        t = (ratio - 0.5) / 0.5
        r = int(round(255 - (255 - 165) * t))
        g = int(round(186 - (186 - 0) * t))
        b = int(round(50 - (50 - 38) * t))
    return f"#{r:02x}{g:02x}{b:02x}"


def esc(text: str) -> str:
    return (
        text.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


def render_panel(
    svg: list[str],
    title: str,
    values: dict[tuple[int, int], int],
    vmax: int,
    x0: float,
    y0: float,
    cell_w: float,
    cell_h: float,
    planes: int,
    sats: int,
    fault_nodes: set[tuple[int, int]],
) -> None:
    panel_w = planes * cell_w
    panel_h = sats * cell_h

    svg.append(
        f'<text x="{x0 + panel_w/2:.1f}" y="{y0 - 18:.1f}" text-anchor="middle" '
        f'font-size="20" font-family="sans-serif">{esc(title)}</text>'
    )
    svg.append(
        f'<rect x="{x0:.1f}" y="{y0:.1f}" width="{panel_w:.1f}" height="{panel_h:.1f}" '
        'fill="#ffffff" stroke="#444444" stroke-width="1.2" />'
    )

    for plane in range(1, planes + 1):
        x = x0 + (plane - 1) * cell_w
        if plane > 1:
            svg.append(
                f'<line x1="{x:.1f}" y1="{y0:.1f}" x2="{x:.1f}" y2="{y0 + panel_h:.1f}" '
                'stroke="#e5e5e5" stroke-width="0.7" />'
            )
        if plane == 1 or plane == planes or plane % 6 == 0:
            svg.append(
                f'<text x="{x + cell_w/2:.1f}" y="{y0 + panel_h + 18:.1f}" text-anchor="middle" '
                f'font-size="10" font-family="sans-serif">{plane}</text>'
            )

    for sat in range(1, sats + 1):
        y = y0 + (sat - 1) * cell_h
        if sat > 1:
            svg.append(
                f'<line x1="{x0:.1f}" y1="{y:.1f}" x2="{x0 + panel_w:.1f}" y2="{y:.1f}" '
                'stroke="#e5e5e5" stroke-width="0.7" />'
            )
        if sat == 1 or sat == sats or sat % 2 == 1:
            svg.append(
                f'<text x="{x0 - 8:.1f}" y="{y + cell_h/2 + 3:.1f}" text-anchor="end" '
                f'font-size="10" font-family="sans-serif">{sat}</text>'
            )

    for plane in range(1, planes + 1):
        for sat in range(1, sats + 1):
            value = values.get((plane, sat), 0)
            x = x0 + (plane - 1) * cell_w
            y = y0 + (sat - 1) * cell_h
            fill = color_for(value, vmax)
            stroke = "#ffffff"
            stroke_w = 0.6
            if (plane, sat) in fault_nodes:
                stroke = "#004b9a"
                stroke_w = 2.0
            svg.append(
                f'<rect x="{x:.1f}" y="{y:.1f}" width="{cell_w:.1f}" height="{cell_h:.1f}" '
                f'fill="{fill}" stroke="{stroke}" stroke-width="{stroke_w:.1f}">'
                f'<title>S{plane}_{sat}: {value}</title></rect>'
            )

    svg.append(
        f'<text x="{x0 + panel_w/2:.1f}" y="{y0 + panel_h + 36:.1f}" text-anchor="middle" '
        'font-size="12" font-family="sans-serif">Plane Index</text>'
    )
    svg.append(
        f'<text x="{x0 - 42:.1f}" y="{y0 + panel_h/2:.1f}" text-anchor="middle" '
        f'transform="rotate(-90 {x0 - 42:.1f},{y0 + panel_h/2:.1f})" '
        'font-size="12" font-family="sans-serif">Sat Index</text>'
    )


def render_legend(svg: list[str], x: float, y: float, vmax: int) -> None:
    legend_w = 260
    legend_h = 16
    steps = 120
    for i in range(steps):
        value = int(round(vmax * i / max(1, steps - 1)))
        fill = color_for(value, vmax)
        xx = x + legend_w * i / steps
        svg.append(
            f'<rect x="{xx:.1f}" y="{y:.1f}" width="{legend_w/steps + 0.8:.2f}" height="{legend_h:.1f}" '
            f'fill="{fill}" stroke="none" />'
        )
    svg.append(
        f'<rect x="{x:.1f}" y="{y:.1f}" width="{legend_w:.1f}" height="{legend_h:.1f}" '
        'fill="none" stroke="#444444" stroke-width="1" />'
    )
    for frac in (0.0, 0.25, 0.5, 0.75, 1.0):
        value = int(round(vmax * frac))
        xx = x + legend_w * frac
        svg.append(
            f'<line x1="{xx:.1f}" y1="{y + legend_h:.1f}" x2="{xx:.1f}" y2="{y + legend_h + 5:.1f}" '
            'stroke="#444444" stroke-width="1" />'
        )
        svg.append(
            f'<text x="{xx:.1f}" y="{y + legend_h + 18:.1f}" text-anchor="middle" '
            f'font-size="10" font-family="sans-serif">{value}</text>'
        )
    svg.append(
        f'<text x="{x + legend_w/2:.1f}" y="{y - 8:.1f}" text-anchor="middle" '
        'font-size="12" font-family="sans-serif">Per-node route change count</text>'
    )


def main() -> None:
    args = parse_args()
    per_node_path = Path(args.per_node)
    meta_path = Path(args.meta)
    out_path = Path(args.output)

    phases = read_per_node(per_node_path)
    meta = read_meta(meta_path)

    fault_nodes, title_hint = parse_fault_nodes(meta)

    all_coords = set()
    vmax = 0
    for phase_values in phases.values():
        for coord, value in phase_values.items():
            all_coords.add(coord)
            vmax = max(vmax, value)

    planes = max((p for p, _ in all_coords), default=72)
    sats = max((s for _, s in all_coords), default=22)

    down_values = phases.get("down", {})
    up_values = phases.get("up", {})

    cell_w = 14.0
    cell_h = 18.0
    margin_left = 70.0
    margin_right = 30.0
    margin_top = 70.0
    margin_bottom = 70.0
    gap = 50.0
    panel_w = planes * cell_w
    panel_h = sats * cell_h
    width = int(math.ceil(margin_left + panel_w * 2 + gap + margin_right))
    height = int(math.ceil(margin_top + panel_h + margin_bottom + 70))

    x1 = margin_left
    x2 = margin_left + panel_w + gap
    y0 = margin_top

    title = f"Link Route Delta Heatmap: {title_hint or per_node_path.parent.name}"
    subtitle = f"Source: {per_node_path.parent}"

    svg: list[str] = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}">',
        '<rect width="100%" height="100%" fill="#ffffff" />',
        f'<text x="{width/2:.1f}" y="30" text-anchor="middle" font-size="24" font-family="sans-serif">{esc(title)}</text>',
        f'<text x="{width/2:.1f}" y="50" text-anchor="middle" font-size="12" fill="#555555" font-family="sans-serif">{esc(subtitle)}</text>',
    ]

    render_panel(svg, "Down", down_values, vmax, x1, y0, cell_w, cell_h, planes, sats, fault_nodes)
    render_panel(svg, "Up", up_values, vmax, x2, y0, cell_w, cell_h, planes, sats, fault_nodes)
    render_legend(svg, width / 2 - 130, height - 45, vmax)

    svg.append(
        f'<text x="{width - 18:.1f}" y="{height - 14:.1f}" text-anchor="end" font-size="10" fill="#666666" font-family="sans-serif">'
        'Blue border marks fault-link endpoints'
        '</text>'
    )
    svg.append("</svg>")

    out_path.write_text("\n".join(svg) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
