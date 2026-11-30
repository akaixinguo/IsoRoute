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


class SharpdDplaneProbe:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.out_dir = Path(args.out_dir).resolve()
        self.samples_path = self.out_dir / "dplane_samples.csv"
        self.summary_path = self.out_dir / "dplane_summary.csv"
        self.phase_path = self.out_dir / "probe_phase.txt"
        self.targets_path = self.out_dir / "targets.txt"
        self.state_file = self.out_dir / "sharp_routes.state"
        self.event_path = self.out_dir / "sharp_cmd.csv"
        self.plot_path = self.out_dir / "queue_curve.svg"
        self.sample_rows: list[list[str]] = []
        self.phase_ts_ns: dict[str, int] = {}
        self.sample_idx = 0
        self.node_names: list[str] = []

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

    def sample_once(self, phase: str, start_ns: int) -> None:
        sample_ts_ns = now_ns()
        rel_ms = (sample_ts_ns - start_ns) / 1_000_000.0
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(self.node_names)) as pool:
            futures = [pool.submit(self.collect_node_sample, node) for node in self.node_names]
            for future in concurrent.futures.as_completed(futures):
                sample = future.result()
                self.sample_rows.append(
                    [
                        str(self.sample_idx),
                        phase,
                        str(sample_ts_ns),
                        f"{rel_ms:.3f}",
                        str(sample["node"]),
                        str(sample["route_updates"]),
                        str(sample["route_update_queue_limit"]),
                        str(sample["route_update_queue_depth"]),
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

    def run_sharp_cmd(self, action: str) -> subprocess.Popen[str]:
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
        if self.args.nexthop:
            args.extend(["--nexthop", self.args.nexthop])
        self.log(f"sharp {action} start")
        return subprocess.Popen(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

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

    def write_phase(self) -> None:
        lines = [
            f"targets={','.join(self.node_names)}",
            f"route_count={self.args.route_count}",
            f"sample_interval_sec={self.args.sample_interval_sec}",
            f"post_install_hold_sec={self.args.post_install_hold_sec}",
            f"post_remove_timeout_sec={self.args.post_remove_timeout_sec}",
            f"quiet_streak={self.args.quiet_streak}",
        ]
        for key in (
            "install_started_ns",
            "install_done_ns",
            "remove_started_ns",
            "remove_done_ns",
            "quiet_reached_ns",
        ):
            lines.append(f"{key}={self.phase_ts_ns.get(key, '')}")
        self.phase_path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def write_summary(self) -> None:
        per_node: dict[str, list[list[str]]] = {}
        for row in self.sample_rows:
            per_node.setdefault(row[4], []).append(row)

        rows: list[list[str]] = []
        for node in sorted(per_node):
            vals = sorted(per_node[node], key=lambda item: (float(item[3]), int(item[0])))
            depths = [int(item[7]) for item in vals]
            nonzero = [item for item in vals if int(item[7]) > 0]
            last_nonzero_rel_ms = nonzero[-1][3] if nonzero else ""
            first_zero_after = ""
            if nonzero:
                last_rel = float(nonzero[-1][3])
                for item in vals:
                    if float(item[3]) > last_rel and int(item[7]) == 0:
                        first_zero_after = item[3]
                        break
            rows.append(
                [
                    node,
                    str(len(vals)),
                    str(max(depths) if depths else 0),
                    str(sum(1 for item in vals if int(item[7]) > 0)),
                    nonzero[0][3] if nonzero else "",
                    last_nonzero_rel_ms,
                    first_zero_after,
                    vals[-1][3] if vals else "",
                    str(depths[-1] if depths else 0),
                ]
            )

        write_csv(
            self.summary_path,
            [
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

    def sample_until(self, phase: str, start_ns: int, deadline_mono: float | None = None) -> None:
        next_tick = time.monotonic()
        while True:
            now_mono = time.monotonic()
            if deadline_mono is not None and now_mono >= deadline_mono:
                return
            self.sample_once(phase, start_ns)
            next_tick += self.args.sample_interval_sec
            sleep_float(max(0.0, next_tick - time.monotonic()))

    def run(self) -> int:
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.node_names = self.list_targets()
        self.targets_path.write_text("\n".join(self.node_names) + "\n", encoding="utf-8")
        self.log(f"targets={','.join(self.node_names)}")
        self.wait_frr_ready()

        start_ns = now_ns()
        self.phase_ts_ns["install_started_ns"] = start_ns
        install_proc = self.run_sharp_cmd("install")
        next_tick = time.monotonic()
        install_output: list[str] = []
        while True:
            self.sample_once("install", start_ns)
            line = install_proc.stdout.readline() if install_proc.stdout else ""
            if line:
                install_output.append(line.rstrip("\n"))
            if install_proc.poll() is not None:
                break
            next_tick += self.args.sample_interval_sec
            sleep_float(max(0.0, next_tick - time.monotonic()))
        if install_proc.stdout:
            install_output.extend([line.rstrip("\n") for line in install_proc.stdout.readlines()])
        install_rc = install_proc.wait()
        self.phase_ts_ns["install_done_ns"] = now_ns()
        if install_rc != 0:
            (self.out_dir / "sharp_install.log").write_text("\n".join(install_output) + "\n", encoding="utf-8")
            raise ProbeError(f"sharp install 失败，见 {(self.out_dir / 'sharp_install.log')}")
        (self.out_dir / "sharp_install.log").write_text("\n".join(install_output) + "\n", encoding="utf-8")

        if self.args.post_install_hold_sec > 0:
            self.sample_until(
                "post_install_hold",
                start_ns,
                deadline_mono=time.monotonic() + self.args.post_install_hold_sec,
            )

        self.phase_ts_ns["remove_started_ns"] = now_ns()
        remove_proc = self.run_sharp_cmd("remove")
        next_tick = time.monotonic()
        remove_output: list[str] = []
        while True:
            self.sample_once("remove", start_ns)
            line = remove_proc.stdout.readline() if remove_proc.stdout else ""
            if line:
                remove_output.append(line.rstrip("\n"))
            if remove_proc.poll() is not None:
                break
            next_tick += self.args.sample_interval_sec
            sleep_float(max(0.0, next_tick - time.monotonic()))
        if remove_proc.stdout:
            remove_output.extend([line.rstrip("\n") for line in remove_proc.stdout.readlines()])
        remove_rc = remove_proc.wait()
        self.phase_ts_ns["remove_done_ns"] = now_ns()
        if remove_rc != 0:
            (self.out_dir / "sharp_remove.log").write_text("\n".join(remove_output) + "\n", encoding="utf-8")
            raise ProbeError(f"sharp remove 失败，见 {(self.out_dir / 'sharp_remove.log')}")
        (self.out_dir / "sharp_remove.log").write_text("\n".join(remove_output) + "\n", encoding="utf-8")

        quiet = 0
        deadline = time.monotonic() + self.args.post_remove_timeout_sec
        next_tick = time.monotonic()
        while time.monotonic() < deadline:
            before = len(self.sample_rows)
            self.sample_once("post_remove", start_ns)
            latest_rows = self.sample_rows[before:]
            total_depth = sum(int(item[7]) for item in latest_rows)
            if total_depth == 0:
                quiet += 1
                if quiet >= self.args.quiet_streak:
                    self.phase_ts_ns["quiet_reached_ns"] = now_ns()
                    break
            else:
                quiet = 0
            next_tick += self.args.sample_interval_sec
            sleep_float(max(0.0, next_tick - time.monotonic()))

        write_csv(
            self.samples_path,
            [
                "sample_idx",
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
        self.write_summary()
        self.write_phase()

        write_csv(
            self.event_path,
            ["event", "ts_ns"],
            [[key, str(self.phase_ts_ns[key])] for key in self.phase_ts_ns],
        )

        plot_cmd = [
            "python3",
            self.args.plot_script,
            "--samples-csv",
            str(self.samples_path),
            "--out-png",
            str(self.plot_path),
            "--title",
            self.args.plot_title or f"sharpd dplane queue: {','.join(self.node_names)}",
        ]
        run_command(plot_cmd, check=True)
        self.log(f"done: {self.out_dir}")
        return 0


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Sample zebra dplane queue during sharpd install/remove.")
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--target-regex", default="^S1_1$")
    parser.add_argument("--route-count", type=int, default=50000)
    parser.add_argument("--sample-interval-sec", type=float, default=0.5)
    parser.add_argument("--post-install-hold-sec", type=float, default=5.0)
    parser.add_argument("--post-remove-timeout-sec", type=float, default=300.0)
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
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    probe = SharpdDplaneProbe(args)
    return probe.run()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ProbeError as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(2)
