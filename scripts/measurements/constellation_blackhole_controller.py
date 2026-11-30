#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from ospf_blackhole_pipeline import parse_multiflow_ping_logs as ping_parser


PHASE_KEYS = [
    "baseline_ready_ns",
    "baseline_confirmed_ns",
    "fault_injected_ns",
    "neighbor_lost_ns",
    "postfault_rib_switched_ns",
    "postfault_fib_switched_ns",
    "first_fib_install_ns",
    "last_fib_install_ns",
    "fault_restored_ns",
    "neighbor_refull_ns",
    "rib_recovered_ns",
    "fib_recovered_ns",
]

PHASE_DERIVED_KEYS = [
    "neighbor_loss_ms",
    "postfault_rib_switch_ms",
    "postfault_fib_switch_ms",
    "rib_to_fib_ms",
    "fib_install_window_ms",
    "postfault_fib_install_start_ms",
    "fault_restore_ms",
    "neighbor_refull_ms",
    "rib_recovery_ms",
    "fib_recovery_ms",
]


class MeasurementError(RuntimeError):
    pass


def env_text(name: str, default: str) -> str:
    return os.environ.get(name, default)


def env_int(name: str, default: int) -> int:
    return int(os.environ.get(name, str(default)))


def env_float(name: str, default: float) -> float:
    return float(os.environ.get(name, str(default)))


def now_wall_ns() -> int:
    return time.time_ns()


def now_mono_ns() -> int:
    return time.monotonic_ns()


def sleep_float(seconds: float) -> None:
    if seconds > 0:
        time.sleep(seconds)


def optional_delta_ms(start_ns: int | None, end_ns: int | None) -> str:
    if start_ns is None or end_ns is None:
        return ""
    return f"{(end_ns - start_ns) / 1_000_000.0:.3f}"


def write_csv(path: Path, header: list[str], rows: list[list[str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh)
        writer.writerow(header)
        writer.writerows(rows)


@dataclass(frozen=True)
class LinkSpec:
    node_a: str
    node_b: str
    if_a: str
    if_b: str
    plane_a: int
    sat_a: int
    plane_b: int
    sat_b: int

    @property
    def link_id(self) -> str:
        return f"{self.node_a}__{self.node_b}"


@dataclass
class PingProcess:
    flow_id: str
    process: subprocess.Popen[str]
    log_file: object


@dataclass
class FibTimelineProbe:
    process: subprocess.Popen[str]
    bt_file: Path
    raw_file: Path
    err_file: Path


@dataclass
class Config:
    out_dir: Path
    links: str
    repeats: int
    ping_interval_sec: float
    pre_fault_sec: float
    measure_sec: float
    settle_sec: float
    ready_timeout_sec: float
    baseline_hold_sec: float
    phase_poll_sec: float
    status_log_sec: float
    flowset_mode: str
    flowset_control_pairs: int
    strict_recovery: bool
    route_proto: str
    fib_idle_ms: int
    fib_max_sec: int
    enable_fib_timeline: bool

    @property
    def ping_interval_ms(self) -> float:
        return self.ping_interval_sec * 1000.0


class Controller:
    def __init__(self, config: Config) -> None:
        self.config = config
        self.links = self.parse_links(config.links)
        self.phase_ts_mono_ns: dict[str, int] = {}
        self.phase_ts_wall_ns: dict[str, int] = {}
        self.active_pings: list[PingProcess] = []
        self.node_pid: dict[str, str] = {}
        self.baseline_flow_dev: dict[str, str] = {}
        self.baseline_flow_rib_dev: dict[str, str] = {}
        self._ns_cond_cache: str | None = None
        self._validate_environment()

    def _validate_environment(self) -> None:
        if os.geteuid() != 0:
            raise MeasurementError("请使用 root 运行。")
        for command in ("docker", "nsenter", "python3"):
            if shutil.which(command) is None:
                raise MeasurementError(f"缺少 {command}")
        self.config.out_dir.mkdir(parents=True, exist_ok=True)
        for link in self.links:
            self._ensure_node_exists(link.node_a)
            self._ensure_node_exists(link.node_b)
            self._ensure_iface_exists(link.node_a, link.if_a)
            self._ensure_iface_exists(link.node_b, link.if_b)

    def log(self, message: str) -> None:
        ts = time.strftime("%F %T")
        print(f"[{ts}] {message}", flush=True)

    def run_command(
        self,
        args: list[str],
        *,
        check: bool = True,
        capture_output: bool = True,
    ) -> str:
        result = subprocess.run(
            args,
            text=True,
            capture_output=capture_output,
            check=False,
        )
        if check and result.returncode != 0:
            detail = (result.stderr or result.stdout or "").strip()
            detail = detail or f"exit={result.returncode}"
            raise MeasurementError(f"命令失败: {' '.join(args)}; {detail}")
        return result.stdout if capture_output else ""

    def docker_exec(self, node: str, *args: str, check: bool = True) -> str:
        return self.run_command(["docker", "exec", node, *args], check=check)

    def nsenter(self, node: str, *args: str, check: bool = True) -> str:
        if node not in self.node_pid:
            pid = self.run_command(["docker", "inspect", "-f", "{{.State.Pid}}", node]).strip()
            if not pid.isdigit() or int(pid) <= 1:
                raise MeasurementError(f"无法获取容器 PID: {node}")
            self.node_pid[node] = pid
        return self.run_command(["nsenter", "-t", self.node_pid[node], "-n", *args], check=check)

    def _ensure_node_exists(self, node: str) -> None:
        running = self.run_command(["docker", "inspect", "-f", "{{.State.Running}}", node], check=True).strip()
        if running != "true":
            raise MeasurementError(f"容器未运行: {node}")

    def _ensure_iface_exists(self, node: str, iface: str) -> None:
        self.docker_exec(node, "ip", "link", "show", iface, check=True)

    def parse_node(self, node: str) -> tuple[int, int]:
        m = re.fullmatch(r"S(\d+)_(\d+)", node)
        if not m:
            raise MeasurementError(f"非法节点名: {node}")
        return int(m.group(1)), int(m.group(2))

    def node_ip(self, node: str) -> str:
        plane, sat = self.parse_node(node)
        return f"10.{plane}.{sat}.1"

    def ifname_for(self, node_from: str, node_to: str) -> str:
        return f"v{node_from}_{node_to}"

    def parse_links(self, raw: str) -> list[LinkSpec]:
        links: list[LinkSpec] = []
        seen: set[str] = set()
        for entry in raw.split(","):
            item = entry.strip()
            if not item:
                continue
            if ":" not in item:
                raise MeasurementError(f"非法链路格式: {item}")
            node_a, node_b = [x.strip() for x in item.split(":", 1)]
            plane_a, sat_a = self.parse_node(node_a)
            plane_b, sat_b = self.parse_node(node_b)
            key = "__".join(sorted((node_a, node_b)))
            if key in seen:
                continue
            seen.add(key)
            links.append(
                LinkSpec(
                    node_a=node_a,
                    node_b=node_b,
                    if_a=self.ifname_for(node_a, node_b),
                    if_b=self.ifname_for(node_b, node_a),
                    plane_a=plane_a,
                    sat_a=sat_a,
                    plane_b=plane_b,
                    sat_b=sat_b,
                )
            )
        if not links:
            raise MeasurementError("未指定任何链路")
        return links

    def wrap_plane(self, plane: int) -> int:
        return ((plane - 1) % 72) + 1

    def wrap_sat(self, sat: int) -> int:
        return ((sat - 1) % 22) + 1

    def node_name(self, plane: int, sat: int) -> str:
        return f"S{self.wrap_plane(plane)}_{self.wrap_sat(sat)}"

    def path_distance(self, node_a: str, node_b: str) -> int:
        plane_a, sat_a = self.parse_node(node_a)
        plane_b, sat_b = self.parse_node(node_b)
        dp = min((plane_a - plane_b) % 72, (plane_b - plane_a) % 72)
        ds = min((sat_a - sat_b) % 22, (sat_b - sat_a) % 22)
        return dp + ds

    def link_is_up(self, node: str, dev: str) -> bool:
        out = self.nsenter(node, "ip", "-o", "link", "show", "dev", dev, check=False)
        return "UP" in out

    def restore_fault(self) -> None:
        for link in self.links:
            self.nsenter(link.node_a, "ip", "link", "set", link.if_a, "up")
            self.nsenter(link.node_b, "ip", "link", "set", link.if_b, "up")

    def inject_fault(self) -> None:
        for link in self.links:
            self.nsenter(link.node_a, "ip", "link", "set", link.if_a, "down")
            self.nsenter(link.node_b, "ip", "link", "set", link.if_b, "down")

    def route_dev_for(self, node: str, dst_ip: str) -> str:
        out = self.nsenter(node, "ip", "route", "get", dst_ip, check=False).strip()
        parts = out.split()
        for idx, token in enumerate(parts[:-1]):
            if token == "dev":
                return parts[idx + 1]
        return ""

    def rib_route_dev_for(self, node: str, dst_ip: str) -> str:
        out = self.docker_exec(node, "vtysh", "-c", f"show ip route {dst_ip}/32 json", check=False).strip()
        if out.startswith("{"):
            try:
                payload = json.loads(out)
            except json.JSONDecodeError:
                payload = {}
            routes = payload.get(f"{dst_ip}/32", [])
            for route in routes:
                for nh in route.get("nexthops", []):
                    iface = str(nh.get("interfaceName") or "").strip()
                    if iface and (nh.get("active") or nh.get("fib") or route.get("selected")):
                        return iface
        return ""

    def ospf_neighbor_output(self, node: str) -> str:
        return self.docker_exec(node, "vtysh", "-c", "show ip ospf neighbor", check=False)

    def _neighbor_is_full(self, output: str, peer_rid: str) -> bool:
        for line in output.splitlines():
            parts = line.split()
            if parts and parts[0] == peer_rid and "Full" in line:
                return True
        return False

    def fault_neighbors_full(self) -> bool:
        for link in self.links:
            out_a = self.ospf_neighbor_output(link.node_a)
            out_b = self.ospf_neighbor_output(link.node_b)
            if not self._neighbor_is_full(out_a, self.node_ip(link.node_b)):
                return False
            if not self._neighbor_is_full(out_b, self.node_ip(link.node_a)):
                return False
        return True

    def fault_neighbors_gone(self) -> bool:
        for link in self.links:
            out_a = self.ospf_neighbor_output(link.node_a)
            out_b = self.ospf_neighbor_output(link.node_b)
            if self._neighbor_is_full(out_a, self.node_ip(link.node_b)):
                return False
            if self._neighbor_is_full(out_b, self.node_ip(link.node_a)):
                return False
        return True

    def endpoint_daemons_ok(self) -> bool:
        endpoints = sorted({link.node_a for link in self.links} | {link.node_b for link in self.links})
        for node in endpoints:
            cfg = self.docker_exec(node, "vtysh", "-c", "show running-config", check=False)
            neigh = self.docker_exec(node, "vtysh", "-c", "show ip ospf neighbor", check=False)
            if "router ospf" not in cfg:
                return False
            if "OSPF is not enabled" in neigh:
                return False
        return True

    def source_nodes_for_flowset(self, flow_rows: list[dict[str, str]]) -> list[str]:
        return sorted({row["src_node"] for row in flow_rows})

    def flowset_reachable_once(self, flow_rows: list[dict[str, str]]) -> bool:
        for row in flow_rows:
            result = subprocess.run(
                [
                    "nsenter",
                    "-t",
                    self.node_pid[row["src_node"]],
                    "-n",
                    "ping",
                    "-n",
                    "-I",
                    row["src_ip"],
                    "-c",
                    "1",
                    "-W",
                    "1",
                    row["dst_ip"],
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            if result.returncode != 0:
                return False
        return True

    def capture_baseline(self, flow_rows: list[dict[str, str]], path: Path) -> None:
        rows: list[list[str]] = []
        for row in flow_rows:
            fib_dev = self.route_dev_for(row["src_node"], row["dst_ip"])
            rib_dev = self.rib_route_dev_for(row["src_node"], row["dst_ip"])
            if not fib_dev:
                raise MeasurementError(f"无法获取 FIB 基线路径: {row['flow_id']}")
            self.baseline_flow_dev[row["flow_id"]] = fib_dev
            self.baseline_flow_rib_dev[row["flow_id"]] = rib_dev
            rows.append([row["flow_id"], row["src_node"], row["dst_node"], row["dst_ip"], fib_dev, rib_dev])
        write_csv(path, ["flow_id", "src_node", "dst_node", "dst_ip", "baseline_fib_dev", "baseline_rib_dev"], rows)

    def load_baseline(self, path: Path) -> bool:
        if not path.exists():
            return False
        with path.open(newline="", encoding="utf-8") as fh:
            rows = list(csv.DictReader(fh))
        if not rows:
            return False
        self.baseline_flow_dev = {row["flow_id"]: row["baseline_fib_dev"] for row in rows}
        self.baseline_flow_rib_dev = {row["flow_id"]: row["baseline_rib_dev"] for row in rows}
        return True

    def flowset_fib_matches_baseline(self, flow_rows: list[dict[str, str]]) -> bool:
        for row in flow_rows:
            baseline = self.baseline_flow_dev.get(row["flow_id"], "")
            if not baseline:
                return False
            if self.route_dev_for(row["src_node"], row["dst_ip"]) != baseline:
                return False
        return True

    def flowset_rib_matches_baseline(self, flow_rows: list[dict[str, str]]) -> bool:
        for row in flow_rows:
            baseline = self.baseline_flow_rib_dev.get(row["flow_id"], "")
            if baseline and self.rib_route_dev_for(row["src_node"], row["dst_ip"]) != baseline:
                return False
        return True

    def any_rib_switched(self, flow_rows: list[dict[str, str]]) -> bool:
        for row in flow_rows:
            baseline = self.baseline_flow_rib_dev.get(row["flow_id"], "")
            current = self.rib_route_dev_for(row["src_node"], row["dst_ip"])
            if baseline and current and current != baseline:
                return True
        return False

    def any_fib_switched(self, flow_rows: list[dict[str, str]]) -> bool:
        for row in flow_rows:
            baseline = self.baseline_flow_dev.get(row["flow_id"], "")
            current = self.route_dev_for(row["src_node"], row["dst_ip"])
            if baseline and current and current != baseline:
                return True
        return False

    def build_flowset(self) -> list[dict[str, str]]:
        items: list[tuple[str, str, str, str]] = []

        for idx, link in enumerate(self.links, start=1):
            li = f"l{idx}"
            items.append((f"{li}_edge_ab", "fault_edge", link.node_a, link.node_b))
            items.append((f"{li}_edge_ba", "fault_edge", link.node_b, link.node_a))

            if link.sat_a == link.sat_b:
                sat = link.sat_a
                left_plane = self.wrap_plane(min(link.plane_a, link.plane_b) - 1)
                right_plane = self.wrap_plane(max(link.plane_a, link.plane_b) + 1)
                items.append((f"{li}_span_ab", "fault_span", self.node_name(left_plane, sat), self.node_name(right_plane, sat)))
                items.append((f"{li}_span_ba", "fault_span", self.node_name(right_plane, sat), self.node_name(left_plane, sat)))
                items.append(
                    (
                        f"{li}_band_lo",
                        "corridor",
                        self.node_name(left_plane, self.wrap_sat(sat - 1)),
                        self.node_name(right_plane, self.wrap_sat(sat - 1)),
                    )
                )
                items.append(
                    (
                        f"{li}_band_hi",
                        "corridor",
                        self.node_name(left_plane, self.wrap_sat(sat + 1)),
                        self.node_name(right_plane, self.wrap_sat(sat + 1)),
                    )
                )
            elif link.plane_a == link.plane_b:
                plane = link.plane_a
                low_sat = min(link.sat_a, link.sat_b)
                high_sat = max(link.sat_a, link.sat_b)
                left_sat = self.wrap_sat(low_sat - 1)
                right_sat = self.wrap_sat(high_sat + 1)
                items.append((f"{li}_span_ab", "fault_span", self.node_name(plane, left_sat), self.node_name(plane, right_sat)))
                items.append((f"{li}_span_ba", "fault_span", self.node_name(plane, right_sat), self.node_name(plane, left_sat)))
                items.append(
                    (
                        f"{li}_band_lo",
                        "corridor",
                        self.node_name(self.wrap_plane(plane - 1), left_sat),
                        self.node_name(self.wrap_plane(plane - 1), right_sat),
                    )
                )
                items.append(
                    (
                        f"{li}_band_hi",
                        "corridor",
                        self.node_name(self.wrap_plane(plane + 1), left_sat),
                        self.node_name(self.wrap_plane(plane + 1), right_sat),
                    )
                )

        control_candidates = [
            "S1_1",
            "S1_22",
            "S18_11",
            "S36_1",
            "S36_22",
            "S54_11",
            "S72_1",
            "S72_22",
        ]
        endpoints = [node for link in self.links for node in (link.node_a, link.node_b)]
        scored: list[tuple[int, str, str]] = []
        for src in control_candidates:
            for dst in control_candidates:
                if src == dst:
                    continue
                score = min(self.path_distance(src, ep) for ep in endpoints) + min(
                    self.path_distance(dst, ep) for ep in endpoints
                )
                scored.append((score, src, dst))
        scored.sort(reverse=True)
        picked = 0
        used_pairs: set[tuple[str, str]] = set()
        for _score, src, dst in scored:
            pair = (src, dst)
            if pair in used_pairs:
                continue
            used_pairs.add(pair)
            items.append((f"control_{picked+1}_ab", "control", src, dst))
            items.append((f"control_{picked+1}_ba", "control", dst, src))
            picked += 1
            if picked >= self.config.flowset_control_pairs:
                break

        seen_flow: set[str] = set()
        rows: list[dict[str, str]] = []
        for flow_id, category, src_node, dst_node in items:
            if src_node == dst_node:
                continue
            key = (src_node, dst_node)
            if key in seen_flow:
                continue
            seen_flow.add(key)
            rows.append(
                {
                    "flow_id": flow_id,
                    "category": category,
                    "src_node": src_node,
                    "dst_node": dst_node,
                    "src_ip": self.node_ip(src_node),
                    "dst_ip": self.node_ip(dst_node),
                    "log_name": f"{flow_id}.ping",
                }
            )

        if self.config.flowset_mode == "fault_edge_only":
            return [row for row in rows if row["category"] == "fault_edge"]
        if self.config.flowset_mode == "fault_adjacent":
            return [row for row in rows if row["category"] in {"fault_edge", "fault_span", "corridor"}]
        if self.config.flowset_mode == "all":
            return rows
        raise MeasurementError(f"未知 FLOWSET_MODE={self.config.flowset_mode}")

    def write_flowset(self, path: Path) -> list[dict[str, str]]:
        rows = self.build_flowset()
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("w", newline="", encoding="utf-8") as fh:
            writer = csv.DictWriter(
                fh,
                fieldnames=["flow_id", "category", "src_node", "dst_node", "src_ip", "dst_ip", "log_name"],
            )
            writer.writeheader()
            writer.writerows(rows)
        return rows

    def write_prefault_audit(self, path: Path, flow_rows: list[dict[str, str]], reasons: list[str]) -> None:
        lines = [
            f"links={self.config.links}",
            f"fault_neighbors_full={'yes' if self.fault_neighbors_full() else 'no'}",
            f"endpoint_daemons_ok={'yes' if self.endpoint_daemons_ok() else 'no'}",
            f"flowset_reachable={'yes' if self.flowset_reachable_once(flow_rows) else 'no'}",
            f"fib_matches_baseline={'yes' if self.flowset_fib_matches_baseline(flow_rows) else 'no' if self.baseline_flow_dev else 'uncaptured'}",
            f"rib_matches_baseline={'yes' if self.flowset_rib_matches_baseline(flow_rows) else 'no' if self.baseline_flow_rib_dev else 'uncaptured'}",
            f"gate_reasons={'none' if not reasons else ','.join(reasons)}",
        ]
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def build_prefault_gate_reasons(self, flow_rows: list[dict[str, str]]) -> list[str]:
        reasons: list[str] = []
        for link in self.links:
            if not self.link_is_up(link.node_a, link.if_a):
                reasons.append(f"{link.node_a}:{link.if_a}_down")
            if not self.link_is_up(link.node_b, link.if_b):
                reasons.append(f"{link.node_b}:{link.if_b}_down")
        if not self.endpoint_daemons_ok():
            reasons.append("endpoint_daemons_not_ready")
        if not self.fault_neighbors_full():
            reasons.append("fault_neighbors_not_full")
        if not self.flowset_reachable_once(flow_rows):
            reasons.append("flowset_not_reachable")
        if self.baseline_flow_dev:
            if not self.flowset_fib_matches_baseline(flow_rows):
                reasons.append("fib_not_back_to_baseline")
            if self.baseline_flow_rib_dev and not self.flowset_rib_matches_baseline(flow_rows):
                reasons.append("rib_not_back_to_baseline")
        return reasons

    def wait_strict_recovery(self, flow_rows: list[dict[str, str]], audit_path: Path, baseline_file: Path) -> None:
        deadline = time.time() + self.config.ready_timeout_sec
        stable_since_ns: int | None = None
        last_report_ns: int | None = None

        self.restore_fault()
        sleep_float(1.0)
        if not self.baseline_flow_dev and not self.load_baseline(baseline_file):
            self.capture_baseline(flow_rows, baseline_file)

        while time.time() < deadline:
            current_ns = now_mono_ns()
            reasons = self.build_prefault_gate_reasons(flow_rows)
            if not reasons:
                if stable_since_ns is None:
                    stable_since_ns = current_ns
                if last_report_ns is None or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000):
                    self.log("prefault gate: green")
                    last_report_ns = current_ns
                if current_ns - stable_since_ns >= int(self.config.baseline_hold_sec * 1_000_000_000):
                    self.phase_ts_mono_ns["baseline_ready_ns"] = stable_since_ns
                    self.phase_ts_mono_ns["baseline_confirmed_ns"] = current_ns
                    self.write_prefault_audit(audit_path, flow_rows, [])
                    sleep_float(self.config.settle_sec)
                    return
                sleep_float(self.config.phase_poll_sec)
                continue

            stable_since_ns = None
            if last_report_ns is None or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000):
                self.log(f"prefault gate: pending reasons={','.join(reasons)}")
                last_report_ns = current_ns
            sleep_float(self.config.phase_poll_sec)

        reasons = self.build_prefault_gate_reasons(flow_rows)
        self.write_prefault_audit(audit_path, flow_rows, reasons)
        raise MeasurementError(f"未在 {self.config.ready_timeout_sec}s 内回到严格基线")

    def start_flowset_pings(self, flow_rows: list[dict[str, str]], logs_dir: Path) -> None:
        logs_dir.mkdir(parents=True, exist_ok=True)
        self.active_pings = []
        for row in flow_rows:
            handle = (logs_dir / row["log_name"]).open("w", encoding="utf-8")
            process = subprocess.Popen(
                [
                    "nsenter",
                    "-t",
                    self.node_pid[row["src_node"]],
                    "-n",
                    "ping",
                    "-n",
                    "-I",
                    row["src_ip"],
                    "-O",
                    "-D",
                    "-i",
                    str(self.config.ping_interval_sec),
                    "-W",
                    "1",
                    row["dst_ip"],
                ],
                stdout=handle,
                stderr=subprocess.STDOUT,
                text=True,
            )
            self.active_pings.append(PingProcess(row["flow_id"], process, handle))

    def stop_flowset_pings(self) -> None:
        for ping in self.active_pings:
            if ping.process.poll() is None:
                ping.process.send_signal(signal.SIGINT)
        for ping in self.active_pings:
            try:
                ping.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                ping.process.kill()
                ping.process.wait(timeout=5)
            finally:
                ping.log_file.close()
        self.active_pings = []

    def build_proto_cond(self) -> str:
        proto_cond = "0"
        for raw in self.config.route_proto.split(","):
            token = raw.strip()
            if not token:
                continue
            if token == "zebra":
                token = "11"
            elif token == "ospf":
                token = "188"
            elif token == "kernel":
                token = "2"
            if not token.isdigit():
                raise MeasurementError(f"非法 ROUTE_PROTO: {token}")
            proto_cond += f" || $proto == {token}"
        return proto_cond

    def build_ns_cond(self) -> str:
        if self._ns_cond_cache is not None:
            return self._ns_cond_cache
        names = self.run_command(["docker", "ps", "--format", "{{.Names}}"]).splitlines()
        satellites = sorted([name.strip() for name in names if re.fullmatch(r"S\d+_\d+", name.strip())])
        cond = "0"
        for name in satellites:
            pid = self.run_command(["docker", "inspect", "-f", "{{.State.Pid}}", name]).strip()
            nslink = os.readlink(f"/proc/{pid}/ns/net")
            inode = nslink.removeprefix("net:[").removesuffix("]")
            if inode.isdigit():
                cond += f" || $ns == {inode}"
        self._ns_cond_cache = cond
        return cond

    def start_fib_timeline_probe(self, run_dir: Path) -> FibTimelineProbe:
        if shutil.which("bpftrace") is None:
            raise MeasurementError("缺少 bpftrace，无法采集 fib timeline")

        bt_file = run_dir / "fib_timeline.bt"
        raw_file = run_dir / "fib_timeline.raw.txt"
        err_file = run_dir / "fib_timeline.err.txt"
        ns_cond = self.build_ns_cond()
        proto_cond = self.build_proto_cond()
        bt_file.write_text(
            f"""#!/usr/bin/env bpftrace
BEGIN
{{
  @add = 0;
  @del = 0;
  @first = 0;
  @last = 0;
  printf("READY\\n");
}}

kprobe:fib_table_insert
{{
  $ns = curtask->nsproxy->net_ns->ns.inum;
  if (!({ns_cond})) {{ return; }}
  if (comm != "zebra" && comm != "zebra_dplane") {{ return; }}
  $cfg = (struct fib_config *)arg2;
  $proto = $cfg->fc_protocol;
  if (!({proto_cond})) {{ return; }}
  if ((uint64)@first == 0) {{ @first = (uint64)nsecs; }}
  @last = (uint64)nsecs;
  @add = @add + 1;
}}

kprobe:fib_table_delete
{{
  $ns = curtask->nsproxy->net_ns->ns.inum;
  if (!({ns_cond})) {{ return; }}
  if (comm != "zebra" && comm != "zebra_dplane") {{ return; }}
  $cfg = (struct fib_config *)arg2;
  $proto = $cfg->fc_protocol;
  if (!({proto_cond})) {{ return; }}
  if ((uint64)@first == 0) {{ @first = (uint64)nsecs; }}
  @last = (uint64)nsecs;
  @del = @del + 1;
}}

interval:s:1
{{
  $seen = (uint64)@add + (uint64)@del;
  if ($seen > 0) {{
    $idle_ms = (uint64)(((uint64)nsecs - (uint64)@last) / 1000000);
    printf("STAT,%llu,%llu,%llu,%llu,%llu\\n", (uint64)nsecs, (uint64)@add, (uint64)@del, (uint64)@first, (uint64)@last);
    if ($idle_ms > (uint64){self.config.fib_idle_ms}) {{ exit(); }}
  }}
}}

interval:s:{self.config.fib_max_sec}
{{
  exit();
}}

END
{{
  printf("FINAL,%llu,%llu,%llu,%llu\\n", (uint64)@add, (uint64)@del, (uint64)@first, (uint64)@last);
}}
""",
            encoding="utf-8",
        )
        raw_fh = raw_file.open("w", encoding="utf-8")
        err_fh = err_file.open("w", encoding="utf-8")
        process = subprocess.Popen(
            ["bpftrace", "-q", str(bt_file)],
            stdout=raw_fh,
            stderr=err_fh,
            text=True,
        )

        deadline = time.time() + 20
        while time.time() < deadline:
            if raw_file.exists() and "READY" in raw_file.read_text(encoding="utf-8", errors="replace"):
                break
            if process.poll() is not None:
                break
            sleep_float(0.1)
        else:
            raw_fh.close()
            err_fh.close()
            raise MeasurementError("fib timeline probe 未进入 READY 状态")

        raw_fh.close()
        err_fh.close()
        return FibTimelineProbe(process=process, bt_file=bt_file, raw_file=raw_file, err_file=err_file)

    def finish_fib_timeline_probe(self, probe: FibTimelineProbe) -> None:
        try:
            probe.process.wait(timeout=self.config.fib_max_sec + 5)
        except subprocess.TimeoutExpired:
            probe.process.terminate()
            try:
                probe.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                probe.process.kill()
                probe.process.wait(timeout=5)

    def parse_fib_timeline_probe(self, raw_file: Path) -> tuple[int | None, int | None, int, int]:
        first_ns: int | None = None
        last_ns: int | None = None
        add_count = 0
        del_count = 0
        for raw in raw_file.read_text(encoding="utf-8", errors="replace").splitlines():
            if not raw.startswith("FINAL,"):
                continue
            parts = raw.split(",")
            if len(parts) >= 5:
                add_count = int(parts[1])
                del_count = int(parts[2])
                first_ns = int(parts[3]) if parts[3].isdigit() and parts[3] != "0" else None
                last_ns = int(parts[4]) if parts[4].isdigit() and parts[4] != "0" else None
        return first_ns, last_ns, add_count, del_count

    def monitor_postfault(self, flow_rows: list[dict[str, str]], deadline_mono_ns: int) -> None:
        last_report_ns: int | None = None
        while True:
            current_ns = now_mono_ns()
            if "neighbor_lost_ns" not in self.phase_ts_mono_ns and self.fault_neighbors_gone():
                self.phase_ts_mono_ns["neighbor_lost_ns"] = current_ns
                self.log("postfault: fault neighbors no longer Full")
            if "postfault_rib_switched_ns" not in self.phase_ts_mono_ns and self.any_rib_switched(flow_rows):
                self.phase_ts_mono_ns["postfault_rib_switched_ns"] = current_ns
                self.log("postfault: critical RIB switched")
            if "postfault_fib_switched_ns" not in self.phase_ts_mono_ns and self.any_fib_switched(flow_rows):
                self.phase_ts_mono_ns["postfault_fib_switched_ns"] = current_ns
                self.log("postfault: critical FIB switched")
            if all(k in self.phase_ts_mono_ns for k in ("neighbor_lost_ns", "postfault_rib_switched_ns", "postfault_fib_switched_ns")):
                return
            if last_report_ns is None or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000):
                self.log(
                    "postfault: "
                    f"neighbor={self.phase_ts_mono_ns.get('neighbor_lost_ns', 'pending')} "
                    f"rib={self.phase_ts_mono_ns.get('postfault_rib_switched_ns', 'pending')} "
                    f"fib={self.phase_ts_mono_ns.get('postfault_fib_switched_ns', 'pending')}"
                )
                last_report_ns = current_ns
            if current_ns >= deadline_mono_ns:
                return
            sleep_float(self.config.phase_poll_sec)

    def monitor_recovery(self, flow_rows: list[dict[str, str]]) -> None:
        deadline = time.time() + self.config.ready_timeout_sec
        last_report_ns: int | None = None
        self.restore_fault()
        self.phase_ts_mono_ns["fault_restored_ns"] = now_mono_ns()
        while time.time() < deadline:
            current_ns = now_mono_ns()
            if "neighbor_refull_ns" not in self.phase_ts_mono_ns and self.fault_neighbors_full():
                self.phase_ts_mono_ns["neighbor_refull_ns"] = current_ns
                self.log("recovery: neighbors back to Full")
            if "rib_recovered_ns" not in self.phase_ts_mono_ns and self.flowset_rib_matches_baseline(flow_rows):
                self.phase_ts_mono_ns["rib_recovered_ns"] = current_ns
                self.log("recovery: RIB back to baseline")
            if "fib_recovered_ns" not in self.phase_ts_mono_ns and self.flowset_fib_matches_baseline(flow_rows):
                self.phase_ts_mono_ns["fib_recovered_ns"] = current_ns
                self.log("recovery: FIB back to baseline")
            if "rib_recovered_ns" in self.phase_ts_mono_ns and "fib_recovered_ns" in self.phase_ts_mono_ns:
                return
            if last_report_ns is None or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000):
                self.log(
                    "recovery: "
                    f"neighbor={self.phase_ts_mono_ns.get('neighbor_refull_ns', 'pending')} "
                    f"rib={self.phase_ts_mono_ns.get('rib_recovered_ns', 'pending')} "
                    f"fib={self.phase_ts_mono_ns.get('fib_recovered_ns', 'pending')}"
                )
                last_report_ns = current_ns
            sleep_float(self.config.phase_poll_sec)
        raise MeasurementError("恢复阶段未在超时内对齐到基线")

    def phase_values(self) -> dict[str, str]:
        values = {key: str(self.phase_ts_mono_ns.get(key, "")) for key in PHASE_KEYS}
        values["neighbor_loss_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_injected_ns"),
            self.phase_ts_mono_ns.get("neighbor_lost_ns"),
        )
        values["postfault_rib_switch_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_injected_ns"),
            self.phase_ts_mono_ns.get("postfault_rib_switched_ns"),
        )
        values["postfault_fib_switch_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_injected_ns"),
            self.phase_ts_mono_ns.get("postfault_fib_switched_ns"),
        )
        values["rib_to_fib_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("postfault_rib_switched_ns"),
            self.phase_ts_mono_ns.get("postfault_fib_switched_ns"),
        )
        values["fib_install_window_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("first_fib_install_ns"),
            self.phase_ts_mono_ns.get("last_fib_install_ns"),
        )
        values["postfault_fib_install_start_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_injected_ns"),
            self.phase_ts_mono_ns.get("first_fib_install_ns"),
        )
        values["fault_restore_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_injected_ns"),
            self.phase_ts_mono_ns.get("fault_restored_ns"),
        )
        values["neighbor_refull_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_restored_ns"),
            self.phase_ts_mono_ns.get("neighbor_refull_ns"),
        )
        values["rib_recovery_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_restored_ns"),
            self.phase_ts_mono_ns.get("rib_recovered_ns"),
        )
        values["fib_recovery_ms"] = optional_delta_ms(
            self.phase_ts_mono_ns.get("fault_restored_ns"),
            self.phase_ts_mono_ns.get("fib_recovered_ns"),
        )
        return values

    def write_phase_audit(self, path: Path, add_count: int, del_count: int) -> None:
        values = self.phase_values()
        lines = [f"{key}={values[key]}" for key in [*PHASE_KEYS, *PHASE_DERIVED_KEYS]]
        lines.append(f"fib_event_add_count={add_count}")
        lines.append(f"fib_event_del_count={del_count}")
        lines.append(f"fault_injected_wall_ns={self.phase_ts_wall_ns.get('fault_injected_ns', '')}")
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def write_run_meta(self, path: Path, repeat: int, flow_rows: list[dict[str, str]]) -> None:
        lines = [
            f"repeat={repeat}",
            f"links={self.config.links}",
            f"flowset_mode={self.config.flowset_mode}",
            f"flow_count={len(flow_rows)}",
            f"ping_interval_sec={self.config.ping_interval_sec}",
            f"pre_fault_sec={self.config.pre_fault_sec}",
            f"measure_sec={self.config.measure_sec}",
            f"strict_recovery={1 if self.config.strict_recovery else 0}",
            f"route_proto={self.config.route_proto}",
        ]
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def parse_run_logs(self, flowset_path: Path, logs_dir: Path, parsed_dir: Path, fault_wall_ns: int) -> None:
        per_flow_rows, category_rows = ping_parser.parse_flow_logs(
            str(flowset_path),
            str(logs_dir),
            fault_wall_ns,
            self.config.ping_interval_ms,
        )
        ping_parser.write_reports(str(parsed_dir), per_flow_rows, category_rows)

    def run_repeat(self, repeat: int) -> None:
        run_dir = self.config.out_dir / f"run_{repeat:03d}"
        logs_dir = run_dir / "logs"
        parsed_dir = run_dir / "parsed"
        flowset_path = run_dir / "flowset.csv"
        prefault_audit = run_dir / "prefault_audit.txt"
        baseline_file = self.config.out_dir / "baseline_flow_dev.csv"
        phase_file = run_dir / "phase_audit.txt"

        run_dir.mkdir(parents=True, exist_ok=True)
        self.phase_ts_mono_ns = {}
        self.phase_ts_wall_ns = {}

        flow_rows = self.write_flowset(flowset_path)
        for node in self.source_nodes_for_flowset(flow_rows):
            self.nsenter(node, "true")
        self.wait_strict_recovery(flow_rows, prefault_audit, baseline_file)

        probe: FibTimelineProbe | None = None
        if self.config.enable_fib_timeline:
            probe = self.start_fib_timeline_probe(run_dir)
        self.log(f"run={repeat} starting {len(flow_rows)} flows")
        self.start_flowset_pings(flow_rows, logs_dir)
        add_count = 0
        del_count = 0
        try:
            sleep_float(self.config.pre_fault_sec)
            self.phase_ts_wall_ns["fault_injected_ns"] = now_wall_ns()
            self.phase_ts_mono_ns["fault_injected_ns"] = now_mono_ns()
            self.inject_fault()
            deadline = self.phase_ts_mono_ns["fault_injected_ns"] + int(self.config.measure_sec * 1_000_000_000)
            self.monitor_postfault(flow_rows, deadline)
            sleep_float(max(0.0, (deadline - now_mono_ns()) / 1_000_000_000.0))
        finally:
            self.stop_flowset_pings()
            if probe is not None:
                self.finish_fib_timeline_probe(probe)

        if probe is not None:
            first_fib, last_fib, add_count, del_count = self.parse_fib_timeline_probe(probe.raw_file)
            if first_fib is not None:
                self.phase_ts_mono_ns["first_fib_install_ns"] = first_fib
            if last_fib is not None:
                self.phase_ts_mono_ns["last_fib_install_ns"] = last_fib

        self.write_run_meta(run_dir / "meta.env", repeat, flow_rows)
        self.parse_run_logs(flowset_path, logs_dir, parsed_dir, self.phase_ts_wall_ns["fault_injected_ns"])
        self.monitor_recovery(flow_rows)
        self.write_phase_audit(phase_file, add_count, del_count)

    def aggregate_repeats(self) -> None:
        per_flow_rows: list[dict[str, str]] = []
        phase_rows: list[dict[str, str]] = []
        by_flow: dict[str, list[dict[str, str]]] = {}

        for run_dir in sorted(self.config.out_dir.glob("run_*")):
            parsed_path = run_dir / "parsed" / "per_flow_blackhole.csv"
            if parsed_path.exists():
                repeat = run_dir.name.split("_", 1)[1]
                with parsed_path.open(newline="", encoding="utf-8") as fh:
                    for row in csv.DictReader(fh):
                        row["repeat"] = repeat
                        per_flow_rows.append(row)
                        by_flow.setdefault(row["flow_id"], []).append(row)
            phase_path = run_dir / "phase_audit.txt"
            if phase_path.exists():
                values: dict[str, str] = {}
                with phase_path.open(encoding="utf-8") as fh:
                    for raw in fh:
                        line = raw.strip()
                        if "=" not in line:
                            continue
                        key, value = line.split("=", 1)
                        values[key] = value
                values["repeat"] = run_dir.name.split("_", 1)[1]
                phase_rows.append(values)

        if per_flow_rows:
            fieldnames = [
                "repeat",
                "flow_id",
                "category",
                "src_node",
                "dst_node",
                "src_ip",
                "dst_ip",
                "blackhole_ms",
                "observed_blackhole_ms",
                "blackhole_state",
                "recovered_within_window",
                "first_loss_ns",
                "recover_ns",
                "last_loss_ns",
                "last_event_ns",
                "reply_count",
                "loss_line_count",
                "log_name",
            ]
            with (self.config.out_dir / "all_repeats_per_flow.csv").open("w", newline="", encoding="utf-8") as fh:
                writer = csv.DictWriter(fh, fieldnames=fieldnames)
                writer.writeheader()
                for row in sorted(per_flow_rows, key=lambda item: (int(item["repeat"]), item["flow_id"])):
                    writer.writerow(row)

        if by_flow:
            summary_rows: list[list[str]] = []
            for flow_id in sorted(by_flow):
                vals = by_flow[flow_id]
                observed = [float(row["observed_blackhole_ms"]) for row in vals]
                recovered = [float(row["blackhole_ms"]) for row in vals if row["blackhole_ms"]]
                summary_rows.append(
                    [
                        flow_id,
                        str(len(vals)),
                        str(sum(1 for row in vals if row["blackhole_state"] == "no_loss")),
                        str(sum(1 for row in vals if row["blackhole_state"] == "recovered")),
                        str(sum(1 for row in vals if row["blackhole_state"] == "unrecovered")),
                        f"{(sum(observed) / len(observed)) if observed else 0.0:.3f}",
                        f"{max(observed) if observed else 0.0:.3f}",
                        f"{(sum(recovered) / len(recovered)) if recovered else 0.0:.3f}",
                        f"{max(recovered) if recovered else 0.0:.3f}",
                    ]
                )
            write_csv(
                self.config.out_dir / "flow_stability_summary.csv",
                [
                    "flow_id",
                    "repeat_count",
                    "no_loss_count",
                    "recovered_count",
                    "unrecovered_count",
                    "avg_observed_blackhole_ms",
                    "max_observed_blackhole_ms",
                    "avg_recovered_blackhole_ms",
                    "max_recovered_blackhole_ms",
                ],
                summary_rows,
            )

        if phase_rows:
            fieldnames = ["repeat", *PHASE_KEYS, *PHASE_DERIVED_KEYS, "fib_event_add_count", "fib_event_del_count", "fault_injected_wall_ns"]
            with (self.config.out_dir / "all_repeats_phase.csv").open("w", newline="", encoding="utf-8") as fh:
                writer = csv.DictWriter(fh, fieldnames=fieldnames)
                writer.writeheader()
                for row in sorted(phase_rows, key=lambda item: int(item["repeat"])):
                    writer.writerow({key: row.get(key, "") for key in fieldnames})

            metric_keys = [
                "neighbor_loss_ms",
                "postfault_rib_switch_ms",
                "postfault_fib_switch_ms",
                "rib_to_fib_ms",
                "fib_install_window_ms",
                "postfault_fib_install_start_ms",
                "fault_restore_ms",
                "neighbor_refull_ms",
                "rib_recovery_ms",
                "fib_recovery_ms",
                "fib_event_add_count",
                "fib_event_del_count",
            ]
            stats_rows: list[list[str]] = []
            for key in metric_keys:
                values: list[float] = []
                for row in phase_rows:
                    raw = (row.get(key) or "").strip()
                    if not raw:
                        continue
                    try:
                        values.append(float(raw))
                    except ValueError:
                        continue
                if not values:
                    continue
                avg = sum(values) / len(values)
                if len(values) > 1:
                    var = sum((value - avg) ** 2 for value in values) / (len(values) - 1)
                    stddev = math.sqrt(var)
                else:
                    stddev = 0.0
                stats_rows.append(
                    [
                        key,
                        str(len(values)),
                        f"{avg:.3f}",
                        f"{min(values):.3f}",
                        f"{max(values):.3f}",
                        f"{stddev:.3f}",
                    ]
                )
            write_csv(
                self.config.out_dir / "phase_stability_summary.csv",
                ["metric", "sample_count", "avg", "min", "max", "stddev"],
                stats_rows,
            )

    def run_measurement(self) -> None:
        stage_file = self.config.out_dir / "stage.status"
        stage_file.write_text(
            f"stage=measure\nstate=running\nts={time.strftime('%F %T')}\nout_dir={self.config.out_dir}\nlinks={self.config.links}\n",
            encoding="utf-8",
        )
        for repeat in range(1, self.config.repeats + 1):
            self.log(f"repeat {repeat}/{self.config.repeats} start")
            self.run_repeat(repeat)
        self.aggregate_repeats()
        stage_file.write_text(
            f"stage=measure\nstate=done\nts={time.strftime('%F %T')}\nout_dir={self.config.out_dir}\nlinks={self.config.links}\n",
            encoding="utf-8",
        )


def add_common_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--links", required=True, help="链路集合，如 S36_11:S37_11,S20_5:S21_5")
    parser.add_argument("--repeats", type=int, default=env_int("REPEATS", 5))
    parser.add_argument("--ping-interval-sec", type=float, default=env_float("PING_INTERVAL_SEC", 0.005))
    parser.add_argument("--pre-fault-sec", type=float, default=env_float("PRE_FAULT_SEC", 1.0))
    parser.add_argument("--measure-sec", type=float, default=env_float("MEASURE_SEC", 12.0))
    parser.add_argument("--settle-sec", type=float, default=env_float("SETTLE_SEC", 3.0))
    parser.add_argument("--ready-timeout-sec", type=float, default=env_float("READY_TIMEOUT_SEC", 180.0))
    parser.add_argument("--baseline-hold-sec", type=float, default=env_float("BASELINE_HOLD_SEC", 5.0))
    parser.add_argument("--phase-poll-sec", type=float, default=env_float("PHASE_POLL_SEC", 0.05))
    parser.add_argument("--status-log-sec", type=float, default=env_float("STATUS_LOG_SEC", 5.0))
    parser.add_argument("--flowset-mode", default=env_text("FLOWSET_MODE", "fault_adjacent"))
    parser.add_argument("--flowset-control-pairs", type=int, default=env_int("FLOWSET_CONTROL_PAIRS", 1))
    parser.add_argument("--route-proto", default=env_text("ROUTE_PROTO", "188,11"))
    parser.add_argument("--fib-idle-ms", type=int, default=env_int("FIB_IDLE_MS", 5000))
    parser.add_argument("--fib-max-sec", type=int, default=env_int("FIB_MAX_SEC", 240))
    parser.add_argument("--enable-fib-timeline", type=int, choices=(0, 1), default=env_int("ENABLE_FIB_TIMELINE", 1))


def build_config(args: argparse.Namespace) -> Config:
    return Config(
        out_dir=Path(args.out_dir),
        links=args.links,
        repeats=args.repeats,
        ping_interval_sec=args.ping_interval_sec,
        pre_fault_sec=args.pre_fault_sec,
        measure_sec=args.measure_sec,
        settle_sec=args.settle_sec,
        ready_timeout_sec=args.ready_timeout_sec,
        baseline_hold_sec=args.baseline_hold_sec,
        phase_poll_sec=args.phase_poll_sec,
        status_log_sec=args.status_log_sec,
        flowset_mode=args.flowset_mode,
        flowset_control_pairs=args.flowset_control_pairs,
        strict_recovery=True,
        route_proto=args.route_proto,
        fib_idle_ms=args.fib_idle_ms,
        fib_max_sec=args.fib_max_sec,
        enable_fib_timeline=bool(args.enable_fib_timeline),
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Blackhole experiment controller for Sxx_yy constellation.")
    subparsers = parser.add_subparsers(dest="command", required=True)
    measure = subparsers.add_parser("measure", help="Run repeated blackhole measurements")
    add_common_args(measure)
    args = parser.parse_args()

    controller = Controller(build_config(args))
    if args.command == "measure":
        controller.run_measurement()
        return 0
    raise MeasurementError(f"未知命令: {args.command}")


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except MeasurementError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        raise SystemExit(2)
