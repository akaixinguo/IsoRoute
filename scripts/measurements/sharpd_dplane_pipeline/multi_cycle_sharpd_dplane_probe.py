#!/usr/bin/env python3
from __future__ import annotations

import argparse
import concurrent.futures
import csv
import re
import shutil
import subprocess
import sys
import time
from collections import defaultdict
from pathlib import Path


class ProbeError(RuntimeError):
    pass


def now_ns() -> int:
    return time.time_ns()


def sleep_float(seconds: float) -> None:
    if seconds > 0:
        time.sleep(seconds)


def run_command(args: list[str], *, check: bool = True) -> str:
    result = subprocess.run(args, text=True, capture_output=True, check=False)
    if check and result.returncode != 0:
        detail = result.stderr.strip() or result.stdout.strip() or f"exit={result.returncode}"
        raise ProbeError(f"命令失败: {' '.join(args)}; {detail}")
    return result.stdout


def write_csv(path: Path, header: list[str], rows: list[list[str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh)
        writer.writerow(header)
        writer.writerows(rows)


class MultiCycleSharpdDplaneProbe:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.out_dir = Path(args.out_dir).resolve()
        self.samples_path = self.out_dir / "dplane_samples.csv"
        self.targets_path = self.out_dir / "targets.txt"
        self.events_path = self.out_dir / "cycle_events.csv"
        self.cycle_summary_path = self.out_dir / "cycle_summary.csv"
        self.node_cycle_summary_path = self.out_dir / "node_cycle_summary.csv"
        self.plot_path = self.out_dir / "queue_curve.svg"
        self.cycle_plot_path = self.out_dir / "cycle_aggregate.svg"
        self.state_file = self.out_dir / "sharp_routes.state"
        self.sample_rows: list[list[str]] = []
        self.event_rows: list[list[str]] = []
        self.sample_idx = 0
        self.node_names: list[str] = []
        self.global_start_ns = 0

        if shutil.which("docker") is None:
            raise ProbeError("缺少 docker")
        if shutil.which("python3") is None:
            raise ProbeError("缺少 python3")
        if not Path(args.inject_script).is_file():
            raise ProbeError(f"缺少注入脚本: {args.inject_script}")
        if not Path(args.plot_script).is_file():
            raise ProbeError(f"缺少绘图脚本: {args.plot_script}")

    def log(self, message: str) -> None:
        print(f"[{time.strftime('%F %T')}] {message}", flush=True)

    def docker_exec(self, node: str, *args: str, check: bool = True) -> str:
        return run_command(["docker", "exec", node, *args], check=check)

    def list_targets(self) -> list[str]:
        out = run_command(["docker", "ps", "--format", "{{.Names}}"], check=True)
        regex = re.compile(self.args.target_regex)
        matched = [line.strip() for line in out.splitlines() if line.strip() and regex.search(line.strip())]
        matched = sorted(dict.fromkeys(matched))
        if not matched:
            raise ProbeError(f"未找到匹配 target-regex={self.args.target_regex} 的容器")
        return matched

    def wait_frr_ready(self) -> None:
        deadline = time.time() + self.args.ready_timeout_sec
        while time.time() < deadline:
            all_ready = True
            for node in self.node_names:
                cfg = self.docker_exec(node, "vtysh", "-c", "show running-config", check=False)
                if "zebra dplane limit" not in cfg:
                    all_ready = False
                    break
                proc_ok = self.docker_exec(
                    node,
                    "sh",
                    "-lc",
                    "pgrep -f '/usr/lib/frr/zebra' >/dev/null && pgrep -f '/usr/lib/frr/sharpd' >/dev/null && echo ready",
                    check=False,
                )
                if "ready" not in proc_ok:
                    all_ready = False
                    break
                version_out = self.docker_exec(node, "vtysh", "-c", "show version", check=False)
                if "FRRouting" not in version_out:
                    all_ready = False
                    break
            if all_ready:
                return
            sleep_float(1.0)
        raise ProbeError("sharpd/zebra 未在超时时间内准备完成")

    def parse_zebra_dplane_detailed(self, output: str) -> dict[str, int]:
        values = {
            "route_updates": 0,
            "route_update_queue_limit": 0,
            "route_update_queue_depth": 0,
            "route_update_queue_max": 0,
            "route_update_errors": 0,
            "other_errors": 0,
        }
        mapping = {
            "Route updates": "route_updates",
            "Route update queue limit": "route_update_queue_limit",
            "Route update queue depth": "route_update_queue_depth",
            "Route update queue max": "route_update_queue_max",
            "Route update errors": "route_update_errors",
            "Other errors": "other_errors",
        }
        for line in output.splitlines():
            if ":" not in line:
                continue
            key, raw_value = line.split(":", 1)
            mapped = mapping.get(key.strip())
            if not mapped:
                continue
            token = raw_value.strip().split()[0]
            if token.isdigit():
                values[mapped] = int(token)
        return values

    def parse_zebra_dplane_providers(self, output: str) -> dict[str, int]:
        values = {
            "kernel_in_q": -1,
            "kernel_in_q_max": -1,
            "kernel_out_q": -1,
            "kernel_out_q_max": -1,
        }
        pattern = re.compile(
            r"^Kernel \((?P<id>\d+)\):\s+in:\s+(?P<in_count>\d+),\s+q:\s+(?P<in_q>\d+),\s+q_max:\s+(?P<in_q_max>\d+),\s+"
            r"out:\s+(?P<out_count>\d+),\s+q:\s+(?P<out_q>\d+),\s+q_max:\s+(?P<out_q_max>\d+)"
        )
        for raw in output.splitlines():
            match = pattern.match(raw.strip())
            if not match:
                continue
            values["kernel_in_q"] = int(match.group("in_q"))
            values["kernel_in_q_max"] = int(match.group("in_q_max"))
            values["kernel_out_q"] = int(match.group("out_q"))
            values["kernel_out_q_max"] = int(match.group("out_q_max"))
            break
        return values

    def collect_node_sample(self, node: str) -> dict[str, int | str]:
        detail = self.parse_zebra_dplane_detailed(
            self.docker_exec(node, "vtysh", "-c", "show zebra dplane detailed", check=False)
        )
        provider = self.parse_zebra_dplane_providers(
            self.docker_exec(node, "vtysh", "-c", "show zebra dplane providers", check=False)
        )
        return {
            "node": node,
            **detail,
            **provider,
        }

    def sample_once(self, cycle_idx: int, phase: str) -> int:
        sample_ts_ns = now_ns()
        rel_ms = (sample_ts_ns - self.global_start_ns) / 1_000_000.0
        total_depth = 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(self.node_names)) as pool:
            futures = [pool.submit(self.collect_node_sample, node) for node in self.node_names]
            for future in concurrent.futures.as_completed(futures):
                sample = future.result()
                depth = int(sample["route_update_queue_depth"])
                total_depth += depth
                self.sample_rows.append(
                    [
                        str(self.sample_idx),
                        str(cycle_idx),
                        phase,
                        str(sample_ts_ns),
                        f"{rel_ms:.3f}",
                        str(sample["node"]),
                        str(sample["route_updates"]),
                        str(sample["route_update_queue_limit"]),
                        str(depth),
                        str(sample["route_update_queue_max"]),
                        str(sample["route_update_errors"]),
                        str(sample["other_errors"]),
                        str(sample["kernel_in_q"]),
                        str(sample["kernel_in_q_max"]),
                        str(sample["kernel_out_q"]),
                        str(sample["kernel_out_q_max"]),
                    ]
                )
        self.sample_idx += 1
        return total_depth

    def sample_until_deadline(self, cycle_idx: int, phase: str, deadline_mono: float) -> None:
        next_tick = time.monotonic()
        while time.monotonic() < deadline_mono:
            self.sample_once(cycle_idx, phase)
            next_tick += self.args.sample_interval_sec
            sleep_float(max(0.0, next_tick - time.monotonic()))

    def event(self, cycle_idx: int, event_name: str) -> int:
        ts_ns = now_ns()
        self.event_rows.append(
            [
                str(cycle_idx),
                event_name,
                str(ts_ns),
                f"{(ts_ns - self.global_start_ns) / 1_000_000.0:.3f}",
            ]
        )
        return ts_ns

    def run_sharp_cmd(self, action: str, cycle_idx: int) -> subprocess.Popen[str]:
        args = [
            "bash",
            self.args.inject_script,
            action,
            "--count",
            str(self.args.route_count),
            "--jobs",
            str(self.args.inject_jobs),
            "--state-file",
            str(self.state_file),
            "--targets-file",
            str(self.targets_path),
            "--timeout",
            str(self.args.inject_timeout_sec),
        ]
        if self.args.start_ip:
            args.extend(["--start", self.args.start_ip])
        # `sharp remove routes` on this FRR build does not accept a nexthop
        # argument, so only pass nexthop on install phases.
        if action == "install" and self.args.nexthop:
            args.extend(["--nexthop", self.args.nexthop])
        self.log(f"round={cycle_idx} sharp {action} start")
        return subprocess.Popen(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def wait_until_quiet(self, cycle_idx: int) -> int | None:
        quiet = 0
        deadline = time.monotonic() + self.args.post_remove_timeout_sec
        next_tick = time.monotonic()
        while time.monotonic() < deadline:
            total_depth = self.sample_once(cycle_idx, "post_remove")
            if total_depth == 0:
                quiet += 1
                if quiet >= self.args.quiet_streak:
                    return self.event(cycle_idx, "quiet_reached")
            else:
                quiet = 0
            next_tick += self.args.sample_interval_sec
            sleep_float(max(0.0, next_tick - time.monotonic()))
        return None

    def run_phase_command(self, cycle_idx: int, action: str, phase_name: str, log_path: Path) -> int:
        proc = self.run_sharp_cmd(action, cycle_idx)
        next_tick = time.monotonic()
        output: list[str] = []
        while True:
            self.sample_once(cycle_idx, phase_name)
            line = proc.stdout.readline() if proc.stdout else ""
            if line:
                output.append(line.rstrip("\n"))
            if proc.poll() is not None:
                break
            next_tick += self.args.sample_interval_sec
            sleep_float(max(0.0, next_tick - time.monotonic()))
        if proc.stdout:
            output.extend([line.rstrip("\n") for line in proc.stdout.readlines()])
        rc = proc.wait()
        log_path.write_text("\n".join(output) + ("\n" if output else ""), encoding="utf-8")
        if rc != 0:
            raise ProbeError(f"round={cycle_idx} sharp {action} 失败，见 {log_path}")
        return rc

    def write_cycle_summary(self) -> None:
        events_by_cycle: dict[int, dict[str, int]] = defaultdict(dict)
        for cycle_idx_str, event_name, ts_ns_str, _ in self.event_rows:
            cycle_idx = int(cycle_idx_str)
            if cycle_idx <= 0:
                continue
            events_by_cycle[cycle_idx][event_name] = int(ts_ns_str)

        samples_by_cycle: dict[int, list[list[str]]] = defaultdict(list)
        for row in self.sample_rows:
            cycle_idx = int(row[1])
            if cycle_idx <= 0:
                continue
            samples_by_cycle[cycle_idx].append(row)

        rows: list[list[str]] = []
        for cycle_idx in sorted(samples_by_cycle):
            vals = sorted(samples_by_cycle[cycle_idx], key=lambda item: (float(item[4]), int(item[0])))
            per_time_total: dict[str, int] = defaultdict(int)
            per_time_kernel_in: dict[str, int] = defaultdict(int)
            per_time_kernel_out: dict[str, int] = defaultdict(int)
            for item in vals:
                key = item[4]
                per_time_total[key] += int(item[8])
                per_time_kernel_in[key] += max(int(item[12]), 0)
                per_time_kernel_out[key] += max(int(item[14]), 0)

            cycle_events = events_by_cycle.get(cycle_idx, {})
            remove_done = cycle_events.get("remove_done")
            quiet_reached = cycle_events.get("quiet_reached")
            drain_ms = ""
            if remove_done is not None and quiet_reached is not None:
                drain_ms = f"{(quiet_reached - remove_done) / 1_000_000.0:.3f}"

            rows.append(
                [
                    str(cycle_idx),
                    str(len(vals)),
                    f"{float(vals[0][4]):.3f}" if vals else "",
                    f"{float(vals[-1][4]):.3f}" if vals else "",
                    str(max((int(item[8]) for item in vals), default=0)),
                    str(max(per_time_total.values(), default=0)),
                    str(max(per_time_kernel_in.values(), default=0)),
                    str(max(per_time_kernel_out.values(), default=0)),
                    str(cycle_events.get("install_started", "")),
                    str(cycle_events.get("install_done", "")),
                    str(cycle_events.get("remove_started", "")),
                    str(cycle_events.get("remove_done", "")),
                    str(cycle_events.get("quiet_reached", "")),
                    drain_ms,
                ]
            )

        write_csv(
            self.cycle_summary_path,
            [
                "cycle_idx",
                "sample_row_count",
                "first_rel_ms",
                "last_rel_ms",
                "max_node_route_update_queue_depth",
                "max_total_route_update_queue_depth",
                "max_total_kernel_in_q",
                "max_total_kernel_out_q",
                "install_started_ns",
                "install_done_ns",
                "remove_started_ns",
                "remove_done_ns",
                "quiet_reached_ns",
                "remove_to_quiet_ms",
            ],
            rows,
        )

    def write_node_cycle_summary(self) -> None:
        grouped: dict[tuple[int, str], list[list[str]]] = defaultdict(list)
        for row in self.sample_rows:
            cycle_idx = int(row[1])
            if cycle_idx <= 0:
                continue
            grouped[(cycle_idx, row[5])].append(row)

        rows: list[list[str]] = []
        for (cycle_idx, node), vals in sorted(grouped.items()):
            ordered = sorted(vals, key=lambda item: (float(item[4]), int(item[0])))
            depths = [int(item[8]) for item in ordered]
            nonzero = [item for item in ordered if int(item[8]) > 0]
            last_nonzero_rel_ms = nonzero[-1][4] if nonzero else ""
            first_zero_after = ""
            if nonzero:
                last_rel = float(nonzero[-1][4])
                for item in ordered:
                    if float(item[4]) > last_rel and int(item[8]) == 0:
                        first_zero_after = item[4]
                        break
            rows.append(
                [
                    str(cycle_idx),
                    node,
                    str(len(ordered)),
                    str(max(depths) if depths else 0),
                    str(sum(1 for item in ordered if int(item[8]) > 0)),
                    nonzero[0][4] if nonzero else "",
                    last_nonzero_rel_ms,
                    first_zero_after,
                    ordered[-1][4] if ordered else "",
                    str(depths[-1] if depths else 0),
                ]
            )

        write_csv(
            self.node_cycle_summary_path,
            [
                "cycle_idx",
                "node",
                "sample_count",
                "max_route_update_queue_depth",
                "nonzero_sample_count",
                "first_nonzero_rel_ms",
                "last_nonzero_rel_ms",
                "first_zero_after_last_nonzero_ms",
                "final_rel_ms",
                "final_depth",
            ],
            rows,
        )

    def write_samples(self) -> None:
        write_csv(
            self.samples_path,
            [
                "sample_idx",
                "cycle_idx",
                "phase",
                "sample_ts_ns",
                "sample_rel_ms",
                "node",
                "route_updates",
                "route_update_queue_limit",
                "route_update_queue_depth",
                "route_update_queue_max",
                "route_update_errors",
                "other_errors",
                "kernel_in_q",
                "kernel_in_q_max",
                "kernel_out_q",
                "kernel_out_q_max",
            ],
            self.sample_rows,
        )

    def write_events(self) -> None:
        write_csv(
            self.events_path,
            ["cycle_idx", "event", "ts_ns", "rel_ms"],
            self.event_rows,
        )

    def write_cycle_plot(self) -> None:
        rows = list(csv.DictReader(self.cycle_summary_path.open(newline="", encoding="utf-8")))
        if not rows:
            return

        width = 1100
        height = 560
        left = 90
        right = 40
        top = 70
        bottom = 60
        plot_w = width - left - right
        plot_h = height - top - bottom
        max_x = max(int(row["cycle_idx"]) for row in rows)
        max_y = max(
            max(int(row["max_total_route_update_queue_depth"]) for row in rows),
            max(int(row["max_total_kernel_in_q"]) for row in rows),
            max(int(row["max_total_kernel_out_q"]) for row in rows),
            1,
        )

        def sx(x: float) -> float:
            return left + ((x - 1) / max(1, max_x - 1)) * plot_w if max_x > 1 else left + plot_w / 2

        def sy(y: float) -> float:
            return top + plot_h - (y / max_y) * plot_h if max_y > 0 else top + plot_h

        def poly(points: list[tuple[float, float]], color: str) -> str:
            coords = " ".join(f"{sx(x):.1f},{sy(y):.1f}" for x, y in points)
            return f'<polyline fill="none" stroke="{color}" stroke-width="2.5" points="{coords}" />'

        series = {
            "max_total_route_update_queue_depth": ("#000000", "max total route queue"),
            "max_total_kernel_in_q": ("#1f77b4", "max total kernel_in_q"),
            "max_total_kernel_out_q": ("#ff7f0e", "max total kernel_out_q"),
        }

        svg: list[str] = [
            f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}">',
            f'<rect width="{width}" height="{height}" fill="white" />',
            '<text x="550" y="30" text-anchor="middle" font-size="22" font-family="sans-serif">Per-cycle aggregate peaks</text>',
            f'<line x1="{left}" y1="{top + plot_h}" x2="{left + plot_w}" y2="{top + plot_h}" stroke="#333" />',
            f'<line x1="{left}" y1="{top}" x2="{left}" y2="{top + plot_h}" stroke="#333" />',
        ]
        for tick in range(6):
            value = max_y * tick / 5
            y = sy(value)
            svg.append(f'<line x1="{left-5}" y1="{y:.1f}" x2="{left + plot_w}" y2="{y:.1f}" stroke="#e5e5e5" />')
            svg.append(f'<text x="{left-10}" y="{y+4:.1f}" text-anchor="end" font-size="11" font-family="sans-serif">{int(round(value))}</text>')
        for row in rows:
            x = int(row["cycle_idx"])
            xx = sx(x)
            svg.append(f'<line x1="{xx:.1f}" y1="{top}" x2="{xx:.1f}" y2="{top + plot_h}" stroke="#f0f0f0" />')
            svg.append(f'<text x="{xx:.1f}" y="{top + plot_h + 22:.1f}" text-anchor="middle" font-size="11" font-family="sans-serif">{x}</text>')
        svg.append(f'<text x="{left + plot_w/2:.1f}" y="{height-16}" text-anchor="middle" font-size="14" font-family="sans-serif">Cycle</text>')
        svg.append(
            f'<text x="24" y="{top + plot_h/2:.1f}" transform="rotate(-90 24,{top + plot_h/2:.1f})" '
            f'text-anchor="middle" font-size="13" font-family="sans-serif">Peak depth</text>'
        )

        legend_x = left + plot_w - 260
        legend_y = 46
        for idx, (key, (color, label)) in enumerate(series.items()):
            points = [(int(row["cycle_idx"]), int(row[key])) for row in rows]
            svg.append(poly(points, color))
            for x, y in points:
                svg.append(f'<circle cx="{sx(x):.1f}" cy="{sy(y):.1f}" r="3.5" fill="{color}" />')
            ly = legend_y + idx * 18
            svg.append(f'<line x1="{legend_x}" y1="{ly}" x2="{legend_x + 18}" y2="{ly}" stroke="{color}" stroke-width="3" />')
            svg.append(f'<text x="{legend_x + 24}" y="{ly + 4}" font-size="12" font-family="sans-serif">{label}</text>')

        svg.append("</svg>")
        self.cycle_plot_path.write_text("\n".join(svg) + "\n", encoding="utf-8")

    def run(self) -> int:
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.node_names = self.list_targets()
        self.targets_path.write_text("\n".join(self.node_names) + "\n", encoding="utf-8")
        self.log(f"targets={','.join(self.node_names)}")
        self.wait_frr_ready()
        self.global_start_ns = now_ns()

        if self.args.pre_cycle_quiet_timeout_sec > 0:
            self.log("probe initial quiet state")
            deadline = time.monotonic() + self.args.pre_cycle_quiet_timeout_sec
            quiet = 0
            next_tick = time.monotonic()
            while time.monotonic() < deadline:
                total_depth = self.sample_once(0, "pre_cycle")
                if total_depth == 0:
                    quiet += 1
                    if quiet >= self.args.quiet_streak:
                        self.event(0, "initial_quiet")
                        break
                else:
                    quiet = 0
                next_tick += self.args.sample_interval_sec
                sleep_float(max(0.0, next_tick - time.monotonic()))

        for cycle_idx in range(1, self.args.cycles + 1):
            self.log(f"round={cycle_idx} begin")
            self.event(cycle_idx, "install_started")
            self.run_phase_command(
                cycle_idx,
                "install",
                "install",
                self.out_dir / f"sharp_install_r{cycle_idx:02d}.log",
            )
            self.event(cycle_idx, "install_done")

            if self.args.post_install_hold_sec > 0:
                self.sample_until_deadline(
                    cycle_idx,
                    "post_install_hold",
                    deadline_mono=time.monotonic() + self.args.post_install_hold_sec,
                )

            self.event(cycle_idx, "remove_started")
            self.run_phase_command(
                cycle_idx,
                "remove",
                "remove",
                self.out_dir / f"sharp_remove_r{cycle_idx:02d}.log",
            )
            self.event(cycle_idx, "remove_done")

            quiet_ts = self.wait_until_quiet(cycle_idx)
            if quiet_ts is None:
                self.log(f"round={cycle_idx} quiet timeout")
            else:
                self.log(f"round={cycle_idx} quiet reached")

            if cycle_idx != self.args.cycles and self.args.inter_cycle_sleep_sec > 0:
                self.sample_until_deadline(
                    cycle_idx,
                    "inter_cycle_idle",
                    deadline_mono=time.monotonic() + self.args.inter_cycle_sleep_sec,
                )

        self.write_samples()
        self.write_events()
        self.write_cycle_summary()
        self.write_node_cycle_summary()

        plot_cmd = [
            "python3",
            self.args.plot_script,
            "--samples-csv",
            str(self.samples_path),
            "--out-png",
            str(self.plot_path),
            "--title",
            self.args.plot_title or f"sharpd multi-cycle dplane queue: {','.join(self.node_names)}",
        ]
        run_command(plot_cmd, check=True)
        self.write_cycle_plot()
        self.log(f"done: {self.out_dir}")
        return 0


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Sample zebra dplane queue during multi-cycle sharpd install/remove.")
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--target-regex", default="^S1_1$")
    parser.add_argument("--cycles", type=int, default=5)
    parser.add_argument("--route-count", type=int, default=50000)
    parser.add_argument("--sample-interval-sec", type=float, default=0.5)
    parser.add_argument("--post-install-hold-sec", type=float, default=5.0)
    parser.add_argument("--post-remove-timeout-sec", type=float, default=300.0)
    parser.add_argument("--inter-cycle-sleep-sec", type=float, default=0.0)
    parser.add_argument("--pre-cycle-quiet-timeout-sec", type=float, default=10.0)
    parser.add_argument("--quiet-streak", type=int, default=5)
    parser.add_argument("--ready-timeout-sec", type=float, default=120.0)
    parser.add_argument("--inject-jobs", type=int, default=1)
    parser.add_argument("--inject-timeout-sec", type=int, default=300)
    parser.add_argument("--start-ip", default="20.0.0.0")
    parser.add_argument("--nexthop", default="10.255.0.1")
    parser.add_argument(
        "--inject-script",
        default="/home/liu/ebpf_code/fpm-ebpf-agent/scripts/Network_sharpd/sharp_inject_routes.sh",
    )
    parser.add_argument(
        "--plot-script",
        default="/home/liu/ebpf_code/fpm-ebpf-agent/scripts/measurements/ospf_blackhole_pipeline/plot_zebra_dplane_queue.py",
    )
    parser.add_argument("--plot-title", default="")
    args = parser.parse_args()
    if args.cycles < 1:
        raise SystemExit("--cycles 必须 >= 1")
    return args


def main() -> int:
    args = parse_args()
    probe = MultiCycleSharpdDplaneProbe(args)
    return probe.run()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ProbeError as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(2)
