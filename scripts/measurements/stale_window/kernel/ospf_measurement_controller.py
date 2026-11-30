#!/usr/bin/env python3
from __future__ import annotations

import argparse
import concurrent.futures
import csv
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import TextIO


SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import parse_multiflow_ping_logs as ping_parser


PHASE_KEYS = [
    "baseline_ready_ns",
    "baseline_confirmed_ns",
    "fault_injected_ns",
    "neighbor_lost_ns",
    "postfault_rib_switched_ns",
    "postfault_fib_switched_ns",
    "route_switched_ns",
    "fault_restored_ns",
    "neighbor_refull_ns",
    "rib_recovered_ns",
    "fib_recovered_ns",
]

PHASE_DERIVED_KEYS = [
    "neighbor_loss_ms",
    "postfault_rib_switch_ms",
    "postfault_fib_switch_ms",
    "postfault_rib_fib_gap_ms",
    "route_switch_ms",
    "baseline_hold_ms",
    "neighbor_refull_ms",
    "rib_recovery_ms",
    "fib_recovery_ms",
    "rib_fib_gap_ms",
    "rib_fib_aligned_ms",
]


class MeasurementError(RuntimeError):
    pass


def env_text(name: str, default: str) -> str:
    return os.environ.get(name, default)


def env_int(name: str, default: int) -> int:
    return int(os.environ.get(name, str(default)))


def env_float(name: str, default: float) -> float:
    return float(os.environ.get(name, str(default)))


def env_bool(name: str, default: bool) -> bool:
    raw = os.environ.get(name)
    if raw is None:
        return default
    return raw not in {"0", "false", "False", "no", "NO"}


def now_ns() -> int:
    return time.time_ns()


def sleep_float(seconds: float) -> None:
    if seconds > 0:
        time.sleep(seconds)


def parse_meta_env(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    with path.open(encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            values[key.strip()] = value.strip()
    return values


def write_csv(path: Path, header: list[str], rows: list[list[str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh)
        writer.writerow(header)
        writer.writerows(rows)


def optional_delta_ms(start_ns: int | None, end_ns: int | None) -> str:
    if start_ns is None or end_ns is None:
        return ""
    return f"{(end_ns - start_ns) / 1_000_000.0:.3f}"


@dataclass
class PingProcess:
    flow_id: str
    process: subprocess.Popen[str]
    log_file: TextIO


@dataclass
class ControllerConfig:
    out_dir: Path
    meta_env: Path
    flowset_mode: str
    repeats: int
    ping_interval_sec: float
    pre_fault_sec: float
    measure_sec: float
    ready_timeout_sec: float
    settle_sec: float
    strict_recovery: bool
    recovery_restart_mode: str
    recovery_observe_timeout_sec: float
    frr_restart_jobs: int
    ospfd_restart_jobs: int
    baseline_hold_sec: float
    phase_poll_sec: float
    status_log_sec: float
    do_precheck: bool
    dplane_nodes_mode: str
    dplane_sample_interval_sec: float
    dplane_post_restore_sec: float

    @property
    def ping_interval_ms(self) -> float:
        return self.ping_interval_sec * 1000.0


class MeasurementController:
    def __init__(self, config: ControllerConfig) -> None:
        self.config = config
        self.meta = parse_meta_env(config.meta_env)
        self.node_pid: dict[str, str] = {}
        self.phase_ts_ns: dict[str, int] = {}
        self.baseline_flow_dev: dict[str, str] = {}
        self.last_gate_reasons: list[str] = []
        self.prefix = self._require_meta("fault_node_a").rsplit("-o", 1)[0]
        self.obs_size = int(self._require_meta("obs_size"))
        self.obs_grid_rows = int(self._require_meta("obs_grid_rows"))
        self.obs_grid_cols = int(self._require_meta("obs_grid_cols"))
        self.fault_node_a = self._require_meta("fault_node_a")
        self.fault_node_b = self._require_meta("fault_node_b")
        self.fault_dev_a = self._require_meta("fault_dev_a")
        self.fault_dev_b = self._require_meta("fault_dev_b")
        self.active_pings: list[PingProcess] = []
        self._validate_environment()

    def _require_meta(self, key: str) -> str:
        value = self.meta.get(key)
        if not value:
            raise MeasurementError(f"meta.env 缺少 {key}")
        return value

    def _validate_environment(self) -> None:
        if os.geteuid() != 0:
            raise MeasurementError("请使用 root 运行。")
        for command in ("docker", "nsenter", "python3"):
            if shutil.which(command) is None:
                raise MeasurementError(f"缺少 {command}")
        if self.obs_grid_rows != 3 or self.obs_grid_cols != 22:
            raise MeasurementError(
                f"当前默认流集只支持 3x22 观测域，收到 {self.obs_grid_rows}x{self.obs_grid_cols}"
            )
        self.config.out_dir.mkdir(parents=True, exist_ok=True)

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
            stderr = result.stderr.strip()
            stdout = result.stdout.strip()
            detail = stderr or stdout or f"exit={result.returncode}"
            raise MeasurementError(f"命令失败: {' '.join(args)}; {detail}")
        return result.stdout if capture_output else ""

    def docker_exec(self, node: str, *args: str, check: bool = True) -> str:
        return self.run_command(["docker", "exec", node, *args], check=check)

    def docker_sh(self, node: str, script: str, check: bool = True) -> str:
        return self.docker_exec(node, "sh", "-lc", script, check=check)

    def nsenter(self, node: str, *args: str, check: bool = True) -> str:
        pid = self.node_pid[node]
        return self.run_command(["nsenter", "-t", pid, "-n", *args], check=check)

    def node_idx(self, row: int, col: int) -> int:
        return (row - 1) * self.obs_grid_cols + col

    def node_name(self, idx: int | str) -> str:
        return f"{self.prefix}-o{int(idx)}"

    def node_row(self, idx: int) -> int:
        return (idx - 1) // self.obs_grid_cols + 1

    def node_col(self, idx: int) -> int:
        return (idx - 1) % self.obs_grid_cols + 1

    def loop_ip_for_obs(self, idx: int | str) -> str:
        return f"10.250.0.{int(idx)}"

    def obs_node_names(self) -> list[str]:
        return [self.node_name(idx) for idx in range(1, self.obs_size + 1)]

    def map_obs_pids(self) -> None:
        for node in self.obs_node_names():
            pid = self.run_command(
                ["docker", "inspect", "-f", "{{.State.Pid}}", node], check=False
            ).strip()
            if not pid.isdigit() or int(pid) <= 1:
                raise MeasurementError(f"无法获取容器 PID: {node}")
            self.node_pid[node] = pid

    def grid_neighbors(self, idx: int) -> list[int]:
        row = self.node_row(idx)
        col = self.node_col(idx)
        neighbors: list[int] = []
        if col > 1:
            neighbors.append(self.node_idx(row, col - 1))
        if col < self.obs_grid_cols:
            neighbors.append(self.node_idx(row, col + 1))
        if row > 1:
            neighbors.append(self.node_idx(row - 1, col))
        if row < self.obs_grid_rows:
            neighbors.append(self.node_idx(row + 1, col))
        return neighbors

    def recovery_node_list(self) -> list[str]:
        seen: set[str] = set()
        for raw_idx in (int(self.fault_node_a.rsplit("-o", 1)[1]), int(self.fault_node_b.rsplit("-o", 1)[1])):
            seen.add(self.node_name(raw_idx))
            for neigh in self.grid_neighbors(raw_idx):
                seen.add(self.node_name(neigh))
        return sorted(seen)

    def link_is_up(self, node: str, dev: str) -> bool:
        out = self.nsenter(node, "ip", "-o", "link", "show", "dev", dev, check=False)
        return "state UP" in out or "UP" in out

    def restore_fault_once(self) -> None:
        self.nsenter(self.fault_node_a, "ip", "link", "set", self.fault_dev_a, "up")
        self.nsenter(self.fault_node_b, "ip", "link", "set", self.fault_dev_b, "up")

    def restore_fault(self) -> None:
        for _ in range(5):
            self.restore_fault_once()
            if self.link_is_up(self.fault_node_a, self.fault_dev_a) and self.link_is_up(
                self.fault_node_b, self.fault_dev_b
            ):
                return
            sleep_float(1.0)
        raise MeasurementError(
            f"恢复故障边接口失败: {self.fault_node_a}:{self.fault_dev_a}, {self.fault_node_b}:{self.fault_dev_b}"
        )

    def inject_fault(self) -> None:
        self.nsenter(self.fault_node_a, "ip", "link", "set", self.fault_dev_a, "down")
        self.nsenter(self.fault_node_b, "ip", "link", "set", self.fault_dev_b, "down")

    def flush_route_cache_on_nodes(self, nodes: list[str]) -> None:
        for node in nodes:
            self.nsenter(node, "ip", "route", "flush", "cache", check=False)

    def generate_flow_rows(self) -> list[dict[str, str]]:
        mid_row = 2
        fault_col = self.obs_grid_cols // 2
        c1 = fault_col
        c2 = fault_col + 1
        left_outer = self.node_idx(1, 1)
        right_outer = self.node_idx(1, self.obs_grid_cols)
        bottom_left = self.node_idx(3, 1)
        bottom_right = self.node_idx(3, self.obs_grid_cols)
        mid_left = self.node_idx(mid_row, 1)
        mid_right = self.node_idx(mid_row, self.obs_grid_cols)

        specs = [
            ("midrow_lr", "midrow_long", mid_left, mid_right, "midrow_lr.ping"),
            ("midrow_rl", "midrow_long", mid_right, mid_left, "midrow_rl.ping"),
            ("toprow_lr", "outerrow_long", left_outer, right_outer, "toprow_lr.ping"),
            ("toprow_rl", "outerrow_long", right_outer, left_outer, "toprow_rl.ping"),
            ("botrow_lr", "outerrow_long", bottom_left, bottom_right, "botrow_lr.ping"),
            ("botrow_rl", "outerrow_long", bottom_right, bottom_left, "botrow_rl.ping"),
            ("diag_tl_br", "diagonal", left_outer, bottom_right, "diag_tl_br.ping"),
            ("diag_br_tl", "diagonal", bottom_right, left_outer, "diag_br_tl.ping"),
            ("diag_tr_bl", "diagonal", right_outer, bottom_left, "diag_tr_bl.ping"),
            ("diag_bl_tr", "diagonal", bottom_left, right_outer, "diag_bl_tr.ping"),
            ("vert_c11_dn", "center_vertical", self.node_idx(1, c1), self.node_idx(3, c1), "vert_c11_dn.ping"),
            ("vert_c11_up", "center_vertical", self.node_idx(3, c1), self.node_idx(1, c1), "vert_c11_up.ping"),
            ("vert_c12_dn", "center_vertical", self.node_idx(1, c2), self.node_idx(3, c2), "vert_c12_dn.ping"),
            ("vert_c12_up", "center_vertical", self.node_idx(3, c2), self.node_idx(1, c2), "vert_c12_up.ping"),
            ("fault_edge_lr", "fault_adjacent", self.node_idx(mid_row, c1), self.node_idx(mid_row, c2), "fault_edge_lr.ping"),
            ("fault_edge_rl", "fault_adjacent", self.node_idx(mid_row, c2), self.node_idx(mid_row, c1), "fault_edge_rl.ping"),
            (
                "fault_span_lr",
                "fault_adjacent",
                self.node_idx(mid_row, c1 - 1),
                self.node_idx(mid_row, c2 + 1),
                "fault_span_lr.ping",
            ),
            (
                "fault_span_rl",
                "fault_adjacent",
                self.node_idx(mid_row, c2 + 1),
                self.node_idx(mid_row, c1 - 1),
                "fault_span_rl.ping",
            ),
        ]

        rows = []
        for flow_id, category, src_node, dst_node, log_name in specs:
            rows.append(
                {
                    "flow_id": flow_id,
                    "category": category,
                    "src_node": str(src_node),
                    "dst_node": str(dst_node),
                    "src_ip": self.loop_ip_for_obs(src_node),
                    "dst_ip": self.loop_ip_for_obs(dst_node),
                    "log_name": log_name,
                }
            )
        if self.config.flowset_mode == "all":
            return rows
        if self.config.flowset_mode == "fault_adjacent":
            return [row for row in rows if row["category"] == "fault_adjacent"]
        if self.config.flowset_mode == "fault_edge_only":
            return [row for row in rows if row["flow_id"] in {"fault_edge_lr", "fault_edge_rl"}]
        raise MeasurementError(
            f"未知 FLOWSET_MODE={self.config.flowset_mode}，支持 all|fault_adjacent|fault_edge_only"
        )

    def write_flowset(self, path: Path) -> list[dict[str, str]]:
        rows = self.generate_flow_rows()
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("w", newline="", encoding="utf-8") as fh:
            writer = csv.DictWriter(
                fh,
                fieldnames=["flow_id", "category", "src_node", "dst_node", "src_ip", "dst_ip", "log_name"],
            )
            writer.writeheader()
            writer.writerows(rows)
        return rows

    def load_flow_rows(self, flowset_path: Path) -> list[dict[str, str]]:
        with flowset_path.open(newline="", encoding="utf-8") as fh:
            return list(csv.DictReader(fh))

    def route_dev_for(self, node: str, dst_ip: str) -> str:
        out = self.nsenter(node, "ip", "route", "get", dst_ip, check=False).strip()
        tokens = out.split()
        for idx, token in enumerate(tokens[:-1]):
            if token == "dev":
                return tokens[idx + 1]
        return ""

    def rib_route_dev_for(self, node: str, dst_ip: str) -> str:
        out_json = self.docker_exec(node, "vtysh", "-c", f"show ip route {dst_ip}/32 json", check=False).strip()
        if out_json.startswith("{"):
            try:
                payload = json.loads(out_json)
            except json.JSONDecodeError:
                payload = {}
            routes = payload.get(f"{dst_ip}/32", [])
            for route in routes:
                for nexthop in route.get("nexthops", []):
                    iface = str(nexthop.get("interfaceName") or "").strip()
                    if iface and (nexthop.get("active") or nexthop.get("fib") or route.get("selected")):
                        return iface
        out = self.docker_exec(node, "vtysh", "-c", f"show ip route {dst_ip}/32", check=False)
        for line in out.splitlines():
            stripped = line.strip()
            if not stripped.startswith("*") or " via " not in stripped:
                continue
            match = re.search(r"\bvia\s+([^,\s]+)", stripped)
            if match:
                return match.group(1)
        return ""

    def dplane_target_nodes(self) -> list[str]:
        if self.config.dplane_nodes_mode == "fault_endpoints":
            return [self.fault_node_a, self.fault_node_b]
        if self.config.dplane_nodes_mode == "recovery":
            return self.recovery_node_list() or [self.fault_node_a, self.fault_node_b]
        if self.config.dplane_nodes_mode == "critical_path":
            nodes = {
                self.fault_node_a,
                self.fault_node_b,
            }
            for src_idx, dst_idx, _expected_dev in self.critical_route_specs():
                nodes.add(self.node_name(src_idx))
                nodes.add(self.node_name(dst_idx))
            return sorted(nodes)
        raise MeasurementError(
            f"未知 DPLANE_NODES_MODE={self.config.dplane_nodes_mode}，支持 recovery|fault_endpoints|critical_path"
        )

    def parse_zebra_dplane_detailed(self, output: str) -> dict[str, int | str]:
        fields: dict[str, int | str] = {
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
            value = raw_value.strip().split()[0]
            if value.isdigit():
                fields[mapped] = int(value)
        return fields

    def parse_zebra_dplane_providers(self, output: str) -> list[dict[str, int | str]]:
        providers: list[dict[str, int | str]] = []
        pattern = re.compile(
            r"^(?P<name>.+?)\s+\((?P<id>\d+)\):\s+"
            r"in:\s+(?P<in_count>\d+),\s+q:\s+(?P<in_q>\d+),\s+q_max:\s+(?P<in_q_max>\d+),\s+"
            r"out:\s+(?P<out_count>\d+),\s+q:\s+(?P<out_q>\d+),\s+q_max:\s+(?P<out_q_max>\d+)"
        )
        for raw_line in output.splitlines():
            line = raw_line.strip()
            match = pattern.match(line)
            if not match:
                continue
            group = match.groupdict()
            providers.append(
                {
                    "provider_name": group["name"].strip(),
                    "provider_id": int(group["id"]),
                    "in_count": int(group["in_count"]),
                    "in_q": int(group["in_q"]),
                    "in_q_max": int(group["in_q_max"]),
                    "out_count": int(group["out_count"]),
                    "out_q": int(group["out_q"]),
                    "out_q_max": int(group["out_q_max"]),
                }
            )
        return providers

    def collect_dplane_sample_for_node(self, node: str) -> dict[str, int | str]:
        detail_out = self.docker_exec(node, "vtysh", "-c", "show zebra dplane detailed", check=False)
        provider_out = self.docker_exec(node, "vtysh", "-c", "show zebra dplane providers", check=False)
        detail = self.parse_zebra_dplane_detailed(detail_out)
        providers = self.parse_zebra_dplane_providers(provider_out)
        kernel = next((provider for provider in providers if provider["provider_name"] == "Kernel"), None)
        return {
            "node": node,
            "route_updates": int(detail["route_updates"]),
            "route_update_queue_limit": int(detail["route_update_queue_limit"]),
            "route_update_queue_depth": int(detail["route_update_queue_depth"]),
            "route_update_queue_max": int(detail["route_update_queue_max"]),
            "route_update_errors": int(detail["route_update_errors"]),
            "other_errors": int(detail["other_errors"]),
            "kernel_in_q": int(kernel["in_q"]) if kernel else -1,
            "kernel_in_q_max": int(kernel["in_q_max"]) if kernel else -1,
            "kernel_out_q": int(kernel["out_q"]) if kernel else -1,
            "kernel_out_q_max": int(kernel["out_q_max"]) if kernel else -1,
        }

    def write_dplane_phase_summary(self, path: Path, nodes: list[str], sample_count: int) -> None:
        lines = [
            f"baseline_ready_ns={self.phase_ts_ns.get('baseline_ready_ns', '')}",
            f"baseline_confirmed_ns={self.phase_ts_ns.get('baseline_confirmed_ns', '')}",
            f"fault_injected_ns={self.phase_ts_ns.get('fault_injected_ns', '')}",
            f"fault_restored_ns={self.phase_ts_ns.get('fault_restored_ns', '')}",
            f"dplane_nodes={','.join(nodes)}",
            f"dplane_sample_count={sample_count}",
            f"dplane_nodes_mode={self.config.dplane_nodes_mode}",
            f"dplane_sample_interval_sec={self.config.dplane_sample_interval_sec}",
            f"dplane_post_restore_sec={self.config.dplane_post_restore_sec}",
        ]
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def run_dplane_queue_probe(self) -> int:
        self.map_obs_pids()
        out_dir = self.config.out_dir
        out_dir.mkdir(parents=True, exist_ok=True)
        if self.config.do_precheck:
            self.log("precheck start")
            precheck_code = self.run_precheck(out_dir / "precheck.csv")
            if precheck_code != 0:
                return precheck_code

        flowset_path = out_dir / "probe_flowset.csv"
        prefault_audit = out_dir / "prefault_audit.txt"
        baseline_file = out_dir / "baseline_flow_dev.csv"
        phase_file = out_dir / "dplane_phase.txt"
        samples_file = out_dir / "dplane_samples.csv"
        summary_file = out_dir / "dplane_summary.csv"
        self.write_flowset(flowset_path)
        self.phase_ts_ns = {}

        self.log("Waiting for strict pre-fault baseline (minimal closure)")
        self.wait_strict_recovery(flowset_path, prefault_audit, baseline_file)

        nodes = self.dplane_target_nodes()
        header = [
            "sample_idx",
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
        ]
        rows: list[list[str]] = []
        self.log(f"dplane probe nodes={','.join(nodes)}")

        self.inject_fault()
        fault_injected_ns = now_ns()
        self.phase_ts_ns["fault_injected_ns"] = fault_injected_ns
        self.log("fault injected; start high-frequency zebra dplane sampling")
        sample_idx = 0
        deadline = time.monotonic() + self.config.measure_sec
        next_tick = time.monotonic()
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(nodes)) as pool:
            while time.monotonic() < deadline:
                sample_ts_ns = now_ns()
                rel_ms = (sample_ts_ns - fault_injected_ns) / 1_000_000.0
                futures = [pool.submit(self.collect_dplane_sample_for_node, node) for node in nodes]
                for future in concurrent.futures.as_completed(futures):
                    sample = future.result()
                    rows.append(
                        [
                            str(sample_idx),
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
                sample_idx += 1
                next_tick += self.config.dplane_sample_interval_sec
                sleep_float(max(0.0, next_tick - time.monotonic()))

            if self.config.dplane_post_restore_sec > 0:
                self.restore_fault()
                self.phase_ts_ns["fault_restored_ns"] = now_ns()
                restore_deadline = time.monotonic() + self.config.dplane_post_restore_sec
                while time.monotonic() < restore_deadline:
                    sample_ts_ns = now_ns()
                    rel_ms = (sample_ts_ns - fault_injected_ns) / 1_000_000.0
                    futures = [pool.submit(self.collect_dplane_sample_for_node, node) for node in nodes]
                    for future in concurrent.futures.as_completed(futures):
                        sample = future.result()
                        rows.append(
                            [
                                str(sample_idx),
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
                    sample_idx += 1
                    next_tick += self.config.dplane_sample_interval_sec
                    sleep_float(max(0.0, next_tick - time.monotonic()))
            else:
                self.restore_fault()
                self.phase_ts_ns["fault_restored_ns"] = now_ns()

        write_csv(samples_file, header, rows)
        summary: list[list[str]] = []
        for node in nodes:
            node_rows = [row for row in rows if row[3] == node]
            depths = [int(row[6]) for row in node_rows]
            kernel_in = [int(row[10]) for row in node_rows if int(row[10]) >= 0]
            kernel_out = [int(row[12]) for row in node_rows if int(row[12]) >= 0]
            nonzero = [row for row in node_rows if int(row[6]) > 0 or int(row[10]) > 0 or int(row[12]) > 0]
            summary.append(
                [
                    node,
                    str(len(node_rows)),
                    str(max(depths) if depths else 0),
                    str(max(kernel_in) if kernel_in else 0),
                    str(max(kernel_out) if kernel_out else 0),
                    str(len(nonzero)),
                    nonzero[0][1] if nonzero else "",
                    nonzero[0][2] if nonzero else "",
                ]
            )
        write_csv(
            summary_file,
            [
                "node",
                "sample_count",
                "max_route_update_queue_depth",
                "max_kernel_in_q",
                "max_kernel_out_q",
                "nonzero_sample_count",
                "first_nonzero_ts_ns",
                "first_nonzero_rel_ms",
            ],
            summary,
        )
        self.write_dplane_phase_summary(phase_file, nodes, sample_idx)
        self.log(f"dplane probe done. Results: {out_dir}")
        return 0

    def flowset_source_nodes(self, flowset_path: Path) -> list[str]:
        return sorted({self.node_name(row["src_node"]) for row in self.load_flow_rows(flowset_path)})

    def flush_route_cache_for_flowset(self, flowset_path: Path) -> None:
        self.flush_route_cache_on_nodes(self.flowset_source_nodes(flowset_path))

    def flowset_reachable_once(self, flowset_path: Path) -> bool:
        for row in self.load_flow_rows(flowset_path):
            src_name = self.node_name(row["src_node"])
            result = subprocess.run(
                [
                    "nsenter",
                    "-t",
                    self.node_pid[src_name],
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

    def ospf_neighbor_output(self, node: str) -> str:
        return self.docker_exec(node, "vtysh", "-c", "show ip ospf neighbor", check=False)

    def fault_neighbors_full(self) -> bool:
        peer_a = self.loop_ip_for_obs(self.fault_node_b.rsplit("-o", 1)[1])
        peer_b = self.loop_ip_for_obs(self.fault_node_a.rsplit("-o", 1)[1])
        out_a = self.ospf_neighbor_output(self.fault_node_a)
        out_b = self.ospf_neighbor_output(self.fault_node_b)
        return self._neighbor_is_full(out_a, peer_a) and self._neighbor_is_full(out_b, peer_b)

    def fault_neighbor_gone(self) -> bool:
        peer_a = self.loop_ip_for_obs(self.fault_node_b.rsplit("-o", 1)[1])
        peer_b = self.loop_ip_for_obs(self.fault_node_a.rsplit("-o", 1)[1])
        out_a = self.ospf_neighbor_output(self.fault_node_a)
        out_b = self.ospf_neighbor_output(self.fault_node_b)
        return (not self._neighbor_is_full(out_a, peer_a)) and (not self._neighbor_is_full(out_b, peer_b))

    def _neighbor_is_full(self, output: str, peer_rid: str) -> bool:
        for line in output.splitlines():
            parts = line.split()
            if parts and parts[0] == peer_rid and "Full" in line:
                return True
        return False

    def ospf_interface_to_peer(self, node: str, peer_idx: int) -> str:
        rid = self.loop_ip_for_obs(peer_idx)
        out = self.ospf_neighbor_output(node)
        for line in out.splitlines():
            parts = line.split()
            if parts and parts[0] == rid and len(parts) >= 4:
                iface = parts[-4]
                return iface.split(":", 1)[0]
        return ""

    def critical_route_specs(self) -> list[tuple[int, int, str]]:
        idx_a = int(self.fault_node_a.rsplit("-o", 1)[1])
        idx_b = int(self.fault_node_b.rsplit("-o", 1)[1])
        row_a = self.node_row(idx_a)
        row_b = self.node_row(idx_b)
        col_a = self.node_col(idx_a)
        col_b = self.node_col(idx_b)
        specs = [
            (idx_a, idx_b, self.fault_dev_a),
            (idx_b, idx_a, self.fault_dev_b),
        ]
        if row_a == row_b and col_b == col_a + 1 and col_a > 1 and col_b < self.obs_grid_cols:
            left_idx = idx_a - 1
            right_idx = idx_b + 1
            left_dev = self.ospf_interface_to_peer(self.node_name(left_idx), idx_a)
            right_dev = self.ospf_interface_to_peer(self.node_name(right_idx), idx_b)
            if left_dev and right_dev:
                specs.extend(
                    [
                        (left_idx, right_idx, left_dev),
                        (right_idx, left_idx, right_dev),
                    ]
                )
        return specs

    def route_uses_dev(self, node: str, dst_ip: str, expected_dev: str) -> bool:
        return self.route_dev_for(node, dst_ip) == expected_dev

    def critical_routes_baselined(self) -> bool:
        for src_idx, dst_idx, expected_dev in self.critical_route_specs():
            if not self.route_uses_dev(self.node_name(src_idx), self.loop_ip_for_obs(dst_idx), expected_dev):
                return False
        return True

    def critical_routes_switched_off_baseline(self) -> bool:
        for src_idx, dst_idx, expected_dev in self.critical_route_specs():
            if self.route_uses_dev(self.node_name(src_idx), self.loop_ip_for_obs(dst_idx), expected_dev):
                return False
        return True

    def any_critical_fib_route_switched_off_baseline(self) -> bool:
        for src_idx, dst_idx, expected_dev in self.critical_route_specs():
            actual_dev = self.route_dev_for(self.node_name(src_idx), self.loop_ip_for_obs(dst_idx))
            if actual_dev != expected_dev:
                return True
        return False

    def any_critical_rib_route_switched_off_baseline(self) -> bool:
        for src_idx, dst_idx, expected_dev in self.critical_route_specs():
            actual_dev = self.rib_route_dev_for(self.node_name(src_idx), self.loop_ip_for_obs(dst_idx))
            if actual_dev != expected_dev:
                return True
        return False

    def capture_flowset_route_baseline(self, flowset_path: Path, baseline_file: Path) -> bool:
        captured: dict[str, str] = {}
        for row in self.load_flow_rows(flowset_path):
            src_name = self.node_name(row["src_node"])
            actual_dev = self.route_dev_for(src_name, row["dst_ip"])
            if not actual_dev:
                return False
            captured[row["flow_id"]] = actual_dev
        self.baseline_flow_dev = captured
        with baseline_file.open("w", encoding="utf-8", newline="") as fh:
            for flow_id, dev in sorted(captured.items()):
                fh.write(f"{flow_id},{dev}\n")
        return True

    def load_flowset_route_baseline(self, baseline_file: Path) -> bool:
        if not baseline_file.exists():
            return False
        loaded: dict[str, str] = {}
        with baseline_file.open(encoding="utf-8") as fh:
            for raw in fh:
                line = raw.strip()
                if not line or "," not in line:
                    continue
                flow_id, dev = line.split(",", 1)
                loaded[flow_id] = dev
        if not loaded:
            return False
        self.baseline_flow_dev = loaded
        return True

    def flowset_routes_match_baseline(self, flowset_path: Path) -> bool:
        matched = True
        for row in self.load_flow_rows(flowset_path):
            expected_dev = self.baseline_flow_dev.get(row["flow_id"], "")
            if not expected_dev:
                continue
            src_name = self.node_name(row["src_node"])
            actual_dev = self.route_dev_for(src_name, row["dst_ip"])
            if actual_dev != expected_dev:
                self.last_gate_reasons.append(
                    f"{src_name}->{self.node_name(row['dst_node'])}:expected_{expected_dev}_actual_{actual_dev or 'none'}"
                )
                matched = False
        return matched

    def flowset_fib_routes_match_baseline_quiet(self, flowset_path: Path) -> bool:
        for row in self.load_flow_rows(flowset_path):
            expected_dev = self.baseline_flow_dev.get(row["flow_id"], "")
            if expected_dev and self.route_dev_for(self.node_name(row["src_node"]), row["dst_ip"]) != expected_dev:
                return False
        return True

    def flowset_rib_routes_match_baseline(self, flowset_path: Path) -> bool:
        for row in self.load_flow_rows(flowset_path):
            expected_dev = self.baseline_flow_dev.get(row["flow_id"], "")
            if expected_dev and self.rib_route_dev_for(self.node_name(row["src_node"]), row["dst_ip"]) != expected_dev:
                return False
        return True

    def frr_stack_status(self, node: str) -> str:
        return self.docker_sh(node, "/usr/lib/frr/frrinit.sh status 2>/dev/null || true", check=False)

    def running_config_has_router_ospf(self, node: str) -> bool:
        out = self.docker_exec(node, "vtysh", "-c", "show running-config", check=False)
        return any(line.startswith("router ospf") for line in out.splitlines())

    def ospf_enabled_on_node(self, node: str) -> bool:
        out = self.ospf_neighbor_output(node)
        return "OSPF is not enabled" not in out

    def recovery_nodes_frr_healthy(self, nodes: list[str]) -> bool:
        for node in nodes:
            status = self.frr_stack_status(node)
            if "Status of watchfrr: running" not in status:
                return False
            if "Status of zebra: running" not in status:
                return False
            if "Status of ospfd: running" not in status:
                return False
            if "Status of staticd: running" not in status:
                return False
            if not self.running_config_has_router_ospf(node):
                return False
            if not self.ospf_enabled_on_node(node):
                return False
        return True

    def build_prefault_gate_reasons(self, flowset_path: Path) -> bool:
        self.last_gate_reasons = []
        if not self.flowset_reachable_once(flowset_path):
            self.last_gate_reasons.append("flowset_unreachable")
        if not self.fault_neighbors_full():
            self.last_gate_reasons.append(f"{self.fault_node_a}:neighbor_to_{self.fault_node_b}_not_full")
            self.last_gate_reasons.append(f"{self.fault_node_b}:neighbor_to_{self.fault_node_a}_not_full")
        if self.baseline_flow_dev and not self.flowset_routes_match_baseline(flowset_path):
            return False
        return not self.last_gate_reasons

    def restart_ospfd_on_nodes(self, nodes: list[str]) -> None:
        self.stop_ospfd_on_nodes(nodes)
        sleep_float(1.0)
        self.start_ospfd_on_nodes(nodes)

    def stop_ospfd_on_nodes(self, nodes: list[str]) -> None:
        script = r'''
pid="$(pidof watchfrr 2>/dev/null | awk '{print $1}')"
[ -n "$pid" ] || exit 0
cmd="$(tr "\0" " " < "/proc/${pid}/cmdline" 2>/dev/null || true)"
[ -n "$cmd" ] || exit 0
echo "$cmd" | tr " " "\n" | grep -qx "ospfd" || exit 0
newcmd="$(printf "%s\n" "$cmd" | awk '{out=""; for(i=1;i<=NF;i++){ if($i!="ospfd"){ out = out (out?" ":"") $i } } print out }')"
kill "$pid" 2>/dev/null || true
for _ in 1 2 3 4 5; do
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done
kill -9 "$pid" 2>/dev/null || true
killall ospfd 2>/dev/null || true
sh -c "$newcmd" >/dev/null 2>&1 &
'''
        for node in nodes:
            self.docker_sh(node, script, check=True)

    def start_ospfd_on_nodes(self, nodes: list[str]) -> None:
        script = r'''
pid="$(pidof watchfrr 2>/dev/null | awk '{print $1}')"
[ -n "$pid" ] || exit 0
cmd="$(tr "\0" " " < "/proc/${pid}/cmdline" 2>/dev/null || true)"
[ -n "$cmd" ] || exit 0
if echo "$cmd" | tr " " "\n" | grep -qx "ospfd"; then
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    vtysh -b >/dev/null 2>&1 && exit 0
    sleep 0.2
  done
  exit 0
fi
newcmd="$(printf "%s\n" "$cmd" | awk '{has=0; for(i=1;i<=NF;i++){ if($i=="ospfd"){has=1} } if(has){print $0; exit} print $0 " ospfd"}')"
kill "$pid" 2>/dev/null || true
for _ in 1 2 3 4 5; do
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done
kill -9 "$pid" 2>/dev/null || true
sh -c "$newcmd" >/dev/null 2>&1 &
for _ in 1 2 3 4 5 6 7 8 9 10; do
  vtysh -b >/dev/null 2>&1 && exit 0
  sleep 0.2
done
'''
        for node in nodes:
            self.docker_sh(node, script, check=True)

    def log_prefault_gate_status(self, state: str, stable_since_ns: int | None = None, now_ns_value: int | None = None) -> None:
        if state == "green":
            hold = ""
            if stable_since_ns is not None and now_ns_value is not None:
                held = (now_ns_value - stable_since_ns) / 1_000_000_000.0
                hold = f"; hold {held:.2f}s/{self.config.baseline_hold_sec}s"
            self.log(f"prefault gate all green{hold}")
            return
        if self.last_gate_reasons:
            self.log(f"prefault gate pending: {'; '.join(self.last_gate_reasons)}")
        else:
            self.log("prefault gate pending: unknown_reason")

    def write_prefault_audit(self, flowset_path: Path, audit_path: Path) -> None:
        lines: list[str] = [
            f"timestamp={int(time.time())}",
            f"fault_node_a={self.fault_node_a}",
            f"fault_node_b={self.fault_node_b}",
            f"fault_dev_a={self.fault_dev_a}",
            f"fault_dev_b={self.fault_dev_b}",
            f"strict_recovery={int(self.config.strict_recovery)}",
            f"recovery_restart_mode={self.config.recovery_restart_mode}",
            f"recovery_nodes={','.join(self.recovery_node_list())}",
            "== link states ==",
            self.nsenter(self.fault_node_a, "ip", "link", "show", self.fault_dev_a, check=False).strip(),
            self.nsenter(self.fault_node_b, "ip", "link", "show", self.fault_dev_b, check=False).strip(),
            "== measured flow routes ==",
        ]
        for row in self.load_flow_rows(flowset_path):
            src_name = self.node_name(row["src_node"])
            dst_name = self.node_name(row["dst_node"])
            baseline_dev = self.baseline_flow_dev.get(row["flow_id"], "unset")
            actual_dev = self.route_dev_for(src_name, row["dst_ip"]) or "none"
            lines.append(
                f"-- {row['flow_id']} {src_name} -> {dst_name} baseline_dev={baseline_dev} actual_dev={actual_dev}"
            )
            lines.append(self.nsenter(src_name, "ip", "route", "get", row["dst_ip"], check=False).strip())
        lines.append("== critical routes ==")
        for src_idx, dst_idx, expected_dev in self.critical_route_specs():
            src_name = self.node_name(src_idx)
            dst_name = self.node_name(dst_idx)
            dst_ip = self.loop_ip_for_obs(dst_idx)
            lines.append(f"-- {src_name} -> {dst_name} expected_dev={expected_dev}")
            lines.append(self.nsenter(src_name, "ip", "route", "get", dst_ip, check=False).strip())
        lines.append("== ospf neigh on fault_node_a ==")
        lines.append(self.ospf_neighbor_output(self.fault_node_a).strip())
        lines.append("== ospf neigh on fault_node_b ==")
        lines.append(self.ospf_neighbor_output(self.fault_node_b).strip())
        lines.append("== frr status on recovery nodes ==")
        for node in self.recovery_node_list():
            lines.append(f"-- {node}")
            lines.append(self.frr_stack_status(node).strip())
        audit_path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def write_recovery_route_audit(self, flowset_path: Path, path: Path) -> None:
        lines = [
            f"timestamp={int(time.time())}",
            f"fault_node_a={self.fault_node_a}",
            f"fault_node_b={self.fault_node_b}",
            f"fault_dev_a={self.fault_dev_a}",
            f"fault_dev_b={self.fault_dev_b}",
            f"fault_restored_ns={self.phase_ts_ns.get('fault_restored_ns', '')}",
            f"neighbor_refull_ns={self.phase_ts_ns.get('neighbor_refull_ns', '')}",
            f"rib_recovered_ns={self.phase_ts_ns.get('rib_recovered_ns', '')}",
            f"fib_recovered_ns={self.phase_ts_ns.get('fib_recovered_ns', '')}",
            "== flow recovery routes ==",
        ]
        for row in self.load_flow_rows(flowset_path):
            src_name = self.node_name(row["src_node"])
            dst_name = self.node_name(row["dst_node"])
            baseline_dev = self.baseline_flow_dev.get(row["flow_id"], "unset")
            rib_dev = self.rib_route_dev_for(src_name, row["dst_ip"]) or "none"
            fib_dev = self.route_dev_for(src_name, row["dst_ip"]) or "none"
            lines.append(
                f"-- {row['flow_id']} {src_name} -> {dst_name} baseline_dev={baseline_dev} rib_dev={rib_dev} fib_dev={fib_dev}"
            )
            lines.append("RIB:")
            lines.append(self.docker_exec(src_name, "vtysh", "-c", f"show ip route {row['dst_ip']}/32", check=False).strip())
            lines.append("FIB:")
            lines.append(self.nsenter(src_name, "ip", "route", "get", row["dst_ip"], check=False).strip())
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def wait_strict_recovery(self, flowset_path: Path, audit_path: Path, baseline_file: Path) -> None:
        deadline = time.time() + self.config.ready_timeout_sec
        stable_since_ns: int | None = None
        last_report_ns: int | None = None
        last_report_state = "init"
        recovery_nodes = self.recovery_node_list() or [self.fault_node_a, self.fault_node_b]

        self.restore_fault()
        sleep_float(1.0)
        self.flush_route_cache_on_nodes(recovery_nodes)
        if self.config.strict_recovery and self.config.recovery_restart_mode == "ospfd_global":
            self.restart_ospfd_on_nodes(self.obs_node_names())
            self.flush_route_cache_on_nodes(self.obs_node_names())
        elif self.config.recovery_restart_mode not in {"none", "ospfd_global"}:
            raise MeasurementError(
                f"未知 RECOVERY_RESTART_MODE={self.config.recovery_restart_mode}，支持 none|ospfd_global"
            )

        self.log("Waiting for strict pre-fault baseline (minimal closure)")
        while time.time() < deadline:
            current_ns = now_ns()
            gate_green = self.build_prefault_gate_reasons(flowset_path)
            if gate_green:
                if not self.baseline_flow_dev:
                    if not (self.load_flowset_route_baseline(baseline_file) or self.capture_flowset_route_baseline(flowset_path, baseline_file)):
                        self.last_gate_reasons = ["baseline_snapshot_capture_failed"]
                        gate_green = False
                if gate_green:
                    if stable_since_ns is None:
                        stable_since_ns = current_ns
                    if (
                        last_report_state != "green"
                        or last_report_ns is None
                        or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000)
                    ):
                        self.log_prefault_gate_status("green", stable_since_ns, current_ns)
                        last_report_ns = current_ns
                        last_report_state = "green"
                    if current_ns - stable_since_ns >= int(self.config.baseline_hold_sec * 1_000_000_000):
                        self.phase_ts_ns["baseline_ready_ns"] = stable_since_ns
                        self.phase_ts_ns["baseline_confirmed_ns"] = current_ns
                        self.write_prefault_audit(flowset_path, audit_path)
                        sleep_float(self.config.settle_sec)
                        return
                    sleep_float(self.config.phase_poll_sec)
                    continue
            stable_since_ns = None
            if (
                last_report_state != "pending"
                or last_report_ns is None
                or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000)
            ):
                self.log_prefault_gate_status("pending")
                last_report_ns = current_ns
                last_report_state = "pending"
            sleep_float(self.config.phase_poll_sec)

        self.write_prefault_audit(flowset_path, audit_path)
        raise MeasurementError(f"观测域未在 {self.config.ready_timeout_sec}s 内恢复到无故障基线状态")

    def start_flowset_pings(self, flowset_path: Path, logs_dir: Path) -> None:
        logs_dir.mkdir(parents=True, exist_ok=True)
        self.active_pings = []
        for row in self.load_flow_rows(flowset_path):
            src_name = self.node_name(row["src_node"])
            log_path = logs_dir / row["log_name"]
            handle = log_path.open("w", encoding="utf-8")
            process = subprocess.Popen(
                [
                    "nsenter",
                    "-t",
                    self.node_pid[src_name],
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
        if not self.active_pings:
            return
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

    def monitor_postfault_phases(self, measure_deadline_ns: int) -> None:
        last_report_ns: int | None = None
        while True:
            current_ns = now_ns()
            if "neighbor_lost_ns" not in self.phase_ts_ns and self.fault_neighbor_gone():
                self.phase_ts_ns["neighbor_lost_ns"] = current_ns
                self.log("postfault phase: fault neighbors no longer Full")
            if "postfault_rib_switched_ns" not in self.phase_ts_ns and self.any_critical_rib_route_switched_off_baseline():
                self.phase_ts_ns["postfault_rib_switched_ns"] = current_ns
                self.log("postfault phase: critical RIB route deviated from baseline")
            self.flush_route_cache_on_nodes([self.fault_node_a, self.fault_node_b])
            if "postfault_fib_switched_ns" not in self.phase_ts_ns and self.any_critical_fib_route_switched_off_baseline():
                self.phase_ts_ns["postfault_fib_switched_ns"] = current_ns
                self.phase_ts_ns["route_switched_ns"] = current_ns
                self.log("postfault phase: critical FIB route deviated from baseline")
            if "route_switched_ns" not in self.phase_ts_ns and self.critical_routes_switched_off_baseline():
                self.phase_ts_ns["route_switched_ns"] = current_ns
                self.log("postfault phase: critical routes switched off baseline")
            if all(key in self.phase_ts_ns for key in ("neighbor_lost_ns", "postfault_rib_switched_ns", "postfault_fib_switched_ns")):
                return
            if last_report_ns is None or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000):
                state = "partial" if self.phase_ts_ns else "waiting"
                self.log(
                    "postfault phase: "
                    f"state={state} "
                    f"neighbor_lost={self.phase_ts_ns.get('neighbor_lost_ns', 'pending')} "
                    f"postfault_rib={self.phase_ts_ns.get('postfault_rib_switched_ns', 'pending')} "
                    f"postfault_fib={self.phase_ts_ns.get('postfault_fib_switched_ns', 'pending')} "
                    f"route_switched={self.phase_ts_ns.get('route_switched_ns', 'pending')}"
                )
                last_report_ns = current_ns
            if current_ns >= measure_deadline_ns:
                return
            sleep_float(self.config.phase_poll_sec)

    def monitor_recovery_alignment(self, flowset_path: Path, recovery_route_audit: Path) -> None:
        deadline = time.time() + self.config.recovery_observe_timeout_sec
        last_report_ns: int | None = None
        self.restore_fault()
        self.phase_ts_ns["fault_restored_ns"] = now_ns()
        self.flush_route_cache_for_flowset(flowset_path)

        while time.time() < deadline:
            current_ns = now_ns()
            if "neighbor_refull_ns" not in self.phase_ts_ns and self.fault_neighbors_full():
                self.phase_ts_ns["neighbor_refull_ns"] = current_ns
                self.log("recovery phase: fault neighbors back to Full")
            if "rib_recovered_ns" not in self.phase_ts_ns and self.flowset_rib_routes_match_baseline(flowset_path):
                self.phase_ts_ns["rib_recovered_ns"] = current_ns
                self.log("recovery phase: RIB returned to baseline")
            self.flush_route_cache_for_flowset(flowset_path)
            if "fib_recovered_ns" not in self.phase_ts_ns and self.flowset_fib_routes_match_baseline_quiet(flowset_path):
                self.phase_ts_ns["fib_recovered_ns"] = current_ns
                self.log("recovery phase: FIB returned to baseline")
            if "rib_recovered_ns" in self.phase_ts_ns and "fib_recovered_ns" in self.phase_ts_ns:
                break
            if last_report_ns is None or current_ns - last_report_ns >= int(self.config.status_log_sec * 1_000_000_000):
                state = "partial" if any(
                    key in self.phase_ts_ns for key in ("neighbor_refull_ns", "rib_recovered_ns", "fib_recovered_ns")
                ) else "waiting"
                self.log(
                    "recovery phase: "
                    f"state={state} "
                    f"neighbor_refull={self.phase_ts_ns.get('neighbor_refull_ns', 'pending')} "
                    f"rib={self.phase_ts_ns.get('rib_recovered_ns', 'pending')} "
                    f"fib={self.phase_ts_ns.get('fib_recovered_ns', 'pending')}"
                )
                last_report_ns = current_ns
            sleep_float(self.config.phase_poll_sec)

        self.write_recovery_route_audit(flowset_path, recovery_route_audit)

    def phase_audit_values(self) -> dict[str, str]:
        values = {key: str(self.phase_ts_ns.get(key, "")) for key in PHASE_KEYS}
        values["neighbor_loss_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("fault_injected_ns"),
            self.phase_ts_ns.get("neighbor_lost_ns"),
        )
        values["postfault_rib_switch_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("fault_injected_ns"),
            self.phase_ts_ns.get("postfault_rib_switched_ns"),
        )
        values["postfault_fib_switch_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("fault_injected_ns"),
            self.phase_ts_ns.get("postfault_fib_switched_ns"),
        )
        values["postfault_rib_fib_gap_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("postfault_rib_switched_ns"),
            self.phase_ts_ns.get("postfault_fib_switched_ns"),
        )
        values["route_switch_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("fault_injected_ns"),
            self.phase_ts_ns.get("route_switched_ns"),
        )
        values["baseline_hold_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("baseline_ready_ns"),
            self.phase_ts_ns.get("baseline_confirmed_ns"),
        )
        values["neighbor_refull_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("fault_restored_ns"),
            self.phase_ts_ns.get("neighbor_refull_ns"),
        )
        values["rib_recovery_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("fault_restored_ns"),
            self.phase_ts_ns.get("rib_recovered_ns"),
        )
        values["fib_recovery_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("fault_restored_ns"),
            self.phase_ts_ns.get("fib_recovered_ns"),
        )
        values["rib_fib_gap_ms"] = optional_delta_ms(
            self.phase_ts_ns.get("rib_recovered_ns"),
            self.phase_ts_ns.get("fib_recovered_ns"),
        )
        restored = self.phase_ts_ns.get("fault_restored_ns")
        rib = self.phase_ts_ns.get("rib_recovered_ns")
        fib = self.phase_ts_ns.get("fib_recovered_ns")
        if restored is None or rib is None or fib is None:
            values["rib_fib_aligned_ms"] = ""
        else:
            values["rib_fib_aligned_ms"] = f"{(max(rib, fib) - restored) / 1_000_000.0:.3f}"
        return values

    def write_phase_audit(self, path: Path) -> None:
        values = self.phase_audit_values()
        lines = [f"{key}={values[key]}" for key in [*PHASE_KEYS, *PHASE_DERIVED_KEYS]]
        path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def parse_run_logs(self, flowset_path: Path, logs_dir: Path, parsed_dir: Path, fault_wall_ns: int) -> None:
        per_flow_rows, category_rows = ping_parser.parse_flow_logs(
            str(flowset_path),
            str(logs_dir),
            fault_wall_ns,
            self.config.ping_interval_ms,
        )
        ping_parser.write_reports(str(parsed_dir), per_flow_rows, category_rows)

    def write_run_meta(self, run_dir: Path, repeat: int, fault_wall_ns: int) -> None:
        lines = [
            f"repeat={repeat}",
            f"fault_wall_ns={fault_wall_ns}",
            f"ping_interval_sec={self.config.ping_interval_sec}",
            f"measure_sec={self.config.measure_sec}",
            f"fault_node_a={self.fault_node_a}",
            f"fault_node_b={self.fault_node_b}",
            f"fault_dev_a={self.fault_dev_a}",
            f"fault_dev_b={self.fault_dev_b}",
            f"meta_source={self.config.meta_env}",
        ]
        (run_dir / "meta.env").write_text("\n".join(lines) + "\n", encoding="utf-8")

    def run_repeat(self, repeat: int) -> None:
        run_dir = self.config.out_dir / f"run_{repeat:03d}"
        logs_dir = run_dir / "logs"
        parsed_dir = run_dir / "parsed"
        flowset_path = run_dir / "flowset.csv"
        prefault_audit = run_dir / "prefault_audit.txt"
        phase_partial = run_dir / "phase_partial.txt"
        phase_path = run_dir / "phase_audit.txt"
        recovery_route_audit = run_dir / "recovery_route_audit.txt"
        baseline_file = self.config.out_dir / "baseline_flow_dev.csv"

        self.phase_ts_ns = {}
        if repeat == 1:
            self.baseline_flow_dev = {}
            if baseline_file.exists():
                baseline_file.unlink()

        run_dir.mkdir(parents=True, exist_ok=True)
        self.write_flowset(flowset_path)
        self.wait_strict_recovery(flowset_path, prefault_audit, baseline_file)

        self.log(f"run={repeat} starting representative flowset")
        self.start_flowset_pings(flowset_path, logs_dir)
        try:
            sleep_float(self.config.pre_fault_sec)
            fault_wall_ns = now_ns()
            self.phase_ts_ns["fault_injected_ns"] = fault_wall_ns
            self.inject_fault()
            measure_deadline_ns = fault_wall_ns + int(self.config.measure_sec * 1_000_000_000)
            self.monitor_postfault_phases(measure_deadline_ns)
            sleep_float(max(0.0, (measure_deadline_ns - now_ns()) / 1_000_000_000.0))
        finally:
            self.stop_flowset_pings()

        self.write_run_meta(run_dir, repeat, fault_wall_ns)
        self.parse_run_logs(flowset_path, logs_dir, parsed_dir, fault_wall_ns)
        self.write_phase_audit(phase_partial)
        (run_dir / "stage.status").write_text("blackhole_done\n", encoding="utf-8")
        self.log(f"run={repeat} blackhole results persisted; waiting for recovery alignment")

        self.monitor_recovery_alignment(flowset_path, recovery_route_audit)
        self.write_phase_audit(phase_path)
        (run_dir / "stage.status").write_text("recovery_done\n", encoding="utf-8")

    def aggregate_repeats(self) -> None:
        rows: list[dict[str, str]] = []
        phase_rows: list[dict[str, str]] = []
        by_flow: dict[str, list[dict[str, str]]] = {}
        for run_dir in sorted(self.config.out_dir.glob("run_*")):
            if not run_dir.is_dir():
                continue
            repeat = run_dir.name.split("_", 1)[1]
            parsed_path = run_dir / "parsed" / "per_flow_blackhole.csv"
            if parsed_path.exists():
                with parsed_path.open(newline="", encoding="utf-8") as fh:
                    for row in csv.DictReader(fh):
                        row["repeat"] = repeat
                        rows.append(row)
                        by_flow.setdefault(row["flow_id"], []).append(row)
            phase_path = run_dir / "phase_audit.txt"
            if phase_path.exists():
                values = {key: "" for key in [*PHASE_KEYS, *PHASE_DERIVED_KEYS]}
                with phase_path.open(encoding="utf-8") as fh:
                    for raw in fh:
                        line = raw.strip()
                        if "=" not in line:
                            continue
                        key, value = line.split("=", 1)
                        if key in values:
                            values[key] = value
                values["repeat"] = repeat
                phase_rows.append(values)

        if rows:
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
                for row in sorted(rows, key=lambda item: (int(item["repeat"]), item["flow_id"])):
                    writer.writerow(row)

        summary_header = [
            "flow_id",
            "repeat_count",
            "no_loss_count",
            "recovered_count",
            "unrecovered_count",
            "avg_observed_blackhole_ms",
            "max_observed_blackhole_ms",
            "avg_recovered_blackhole_ms",
            "max_recovered_blackhole_ms",
        ]
        summary_rows: list[list[str]] = []
        for flow_id in sorted(by_flow):
            vals = by_flow[flow_id]
            no_loss_count = sum(1 for row in vals if row["blackhole_state"] == "no_loss")
            recovered_rows = [row for row in vals if row["blackhole_state"] == "recovered"]
            unrecovered_count = sum(1 for row in vals if row["blackhole_state"] == "unrecovered")
            observed_values = [float(row["observed_blackhole_ms"]) for row in vals if row["observed_blackhole_ms"]]
            recovered_values = [float(row["blackhole_ms"]) for row in recovered_rows if row["blackhole_ms"]]
            summary_rows.append(
                [
                    flow_id,
                    str(len(vals)),
                    str(no_loss_count),
                    str(len(recovered_rows)),
                    str(unrecovered_count),
                    f"{(sum(observed_values) / len(observed_values)) if observed_values else 0.0:.3f}",
                    f"{max(observed_values) if observed_values else 0.0:.3f}",
                    f"{(sum(recovered_values) / len(recovered_values)) if recovered_values else 0.0:.3f}",
                    f"{max(recovered_values) if recovered_values else 0.0:.3f}",
                ]
            )
        write_csv(self.config.out_dir / "flow_stability_summary.csv", summary_header, summary_rows)

        with (self.config.out_dir / "all_repeats_phase.csv").open("w", newline="", encoding="utf-8") as fh:
            writer = csv.DictWriter(fh, fieldnames=["repeat", *PHASE_KEYS, *PHASE_DERIVED_KEYS])
            writer.writeheader()
            for row in sorted(phase_rows, key=lambda item: int(item["repeat"])):
                writer.writerow(row)

    def run_precheck(self, out_csv: Path) -> int:
        rows = self.generate_flow_rows()
        filtered = []
        if self.config.flowset_mode == "fault_adjacent":
            filtered = rows
        elif self.config.flowset_mode == "fault_edge_only":
            filtered = [row for row in rows if row["flow_id"] in {"fault_edge_lr", "fault_edge_rl"}]
        else:
            filtered = [row for row in rows if row["category"] == "fault_adjacent"]

        output_rows: list[list[str]] = []
        all_ok = True
        for row in filtered:
            src_name = self.node_name(row["src_node"])
            dst_name = self.node_name(row["dst_node"])
            route_dev = self.route_dev_for(src_name, row["dst_ip"]) or "none"
            result = subprocess.run(
                [
                    "nsenter",
                    "-t",
                    self.node_pid[src_name],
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
            ping_ok = "1" if result.returncode == 0 else "0"
            if ping_ok == "0" or route_dev == "none":
                all_ok = False
            output_rows.append(
                [row["flow_id"], src_name, dst_name, row["src_ip"], row["dst_ip"], route_dev, ping_ok]
            )
            print(f"{row['flow_id']} route_dev={route_dev} ping_ok={ping_ok}")

        write_csv(
            out_csv,
            ["flow_id", "src_node", "dst_node", "src_ip", "dst_ip", "route_dev", "ping_ok"],
            output_rows,
        )
        print(f"precheck_csv={out_csv}")
        return 0 if all_ok else 3

    def run_measurement(self) -> None:
        self.map_obs_pids()
        try:
            for repeat in range(1, self.config.repeats + 1):
                self.run_repeat(repeat)
        finally:
            self.stop_flowset_pings()
            try:
                self.restore_fault()
            except Exception:
                pass
        self.aggregate_repeats()
        self.log(f"Done. Results: {self.config.out_dir}")

    def run_full(self) -> int:
        self.map_obs_pids()
        if self.config.do_precheck:
            precheck_csv = self.config.out_dir / "precheck.csv"
            status_path = self.config.out_dir / "test.status"
            status_path.write_text(
                f"stage=precheck\nstate=running\nts={time.strftime('%F %T')}\nout_dir={self.config.out_dir}\nmeta_env={self.config.meta_env}\n",
                encoding="utf-8",
            )
            self.log("precheck start")
            code = self.run_precheck(precheck_csv)
            if code != 0:
                (self.config.out_dir / "test.exit").write_text(str(code) + "\n", encoding="utf-8")
                return code
            status_path.write_text(
                f"stage=precheck\nstate=done\nts={time.strftime('%F %T')}\nout_dir={self.config.out_dir}\nmeta_env={self.config.meta_env}\n",
                encoding="utf-8",
            )
        else:
            self.log("skip precheck (DO_PRECHECK=0)")

        status_path = self.config.out_dir / "test.status"
        status_path.write_text(
            f"stage=measure\nstate=running\nts={time.strftime('%F %T')}\nout_dir={self.config.out_dir}\nmeta_env={self.config.meta_env}\n",
            encoding="utf-8",
        )
        self.log("measure start")
        self.run_measurement()
        status_path.write_text(
            f"stage=measure\nstate=done\nts={time.strftime('%F %T')}\nout_dir={self.config.out_dir}\nmeta_env={self.config.meta_env}\n",
            encoding="utf-8",
        )
        (self.config.out_dir / "test.exit").write_text("0\n", encoding="utf-8")
        return 0


def build_config(args: argparse.Namespace) -> ControllerConfig:
    out_dir = Path(args.out_dir).resolve() if getattr(args, "out_dir", None) else Path(".").resolve()
    meta_env = Path(args.meta_env).resolve()
    return ControllerConfig(
        out_dir=out_dir,
        meta_env=meta_env,
        flowset_mode=args.flowset_mode,
        repeats=args.repeats,
        ping_interval_sec=args.ping_interval_sec,
        pre_fault_sec=args.pre_fault_sec,
        measure_sec=args.measure_sec,
        ready_timeout_sec=args.ready_timeout_sec,
        settle_sec=args.settle_sec,
        strict_recovery=args.strict_recovery,
        recovery_restart_mode=args.recovery_restart_mode,
        recovery_observe_timeout_sec=args.recovery_observe_timeout_sec,
        frr_restart_jobs=args.frr_restart_jobs,
        ospfd_restart_jobs=args.ospfd_restart_jobs,
        baseline_hold_sec=args.baseline_hold_sec,
        phase_poll_sec=args.phase_poll_sec,
        status_log_sec=args.status_log_sec,
        do_precheck=args.do_precheck,
        dplane_nodes_mode=args.dplane_nodes_mode,
        dplane_sample_interval_sec=args.dplane_sample_interval_sec,
        dplane_post_restore_sec=args.dplane_post_restore_sec,
    )


def add_common_args(parser: argparse.ArgumentParser, include_out_dir: bool = True) -> None:
    if include_out_dir:
        parser.add_argument("--out-dir", required=True)
    parser.add_argument("--meta-env", required=True)
    parser.add_argument("--flowset-mode", default=env_text("FLOWSET_MODE", "fault_edge_only"))
    parser.add_argument("--repeats", type=int, default=env_int("REPEATS", 5))
    parser.add_argument("--ping-interval-sec", type=float, default=env_float("PING_INTERVAL_SEC", 0.005))
    parser.add_argument("--pre-fault-sec", type=float, default=env_float("PRE_FAULT_SEC", 1.0))
    parser.add_argument("--measure-sec", type=float, default=env_float("MEASURE_SEC", 30.0))
    parser.add_argument("--ready-timeout-sec", type=float, default=env_float("READY_TIMEOUT_SEC", 420.0))
    parser.add_argument("--settle-sec", type=float, default=env_float("SETTLE_SEC", 3.0))
    parser.add_argument("--strict-recovery", type=lambda x: x not in {"0", "false", "False"}, default=env_bool("STRICT_RECOVERY", True))
    parser.add_argument("--recovery-restart-mode", default=env_text("RECOVERY_RESTART_MODE", "none"))
    parser.add_argument(
        "--recovery-observe-timeout-sec",
        type=float,
        default=env_float("RECOVERY_OBSERVE_TIMEOUT_SEC", 420.0),
    )
    parser.add_argument("--frr-restart-jobs", type=int, default=env_int("FRR_RESTART_JOBS", 8))
    parser.add_argument("--ospfd-restart-jobs", type=int, default=env_int("OSPFD_RESTART_JOBS", 8))
    parser.add_argument("--baseline-hold-sec", type=float, default=env_float("BASELINE_HOLD_SEC", 5.0))
    parser.add_argument("--phase-poll-sec", type=float, default=env_float("PHASE_POLL_SEC", 0.05))
    parser.add_argument("--status-log-sec", type=float, default=env_float("STATUS_LOG_SEC", 5.0))
    parser.add_argument("--do-precheck", type=lambda x: x not in {"0", "false", "False"}, default=env_bool("DO_PRECHECK", True))
    parser.add_argument("--dplane-nodes-mode", default=env_text("DPLANE_NODES_MODE", "recovery"))
    parser.add_argument("--dplane-sample-interval-sec", type=float, default=env_float("DPLANE_SAMPLE_INTERVAL_SEC", 0.05))
    parser.add_argument("--dplane-post-restore-sec", type=float, default=env_float("DPLANE_POST_RESTORE_SEC", 0.0))


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Python controller for OSPF baseline/fault/recovery measurements."
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    precheck = subparsers.add_parser("precheck", help="Run one-shot flow precheck")
    add_common_args(precheck, include_out_dir=False)
    precheck.add_argument("--out-csv", required=True)

    dplane = subparsers.add_parser("dplane", help="Run one-shot baseline/fault zebra dplane queue probe")
    add_common_args(dplane, include_out_dir=True)

    measure = subparsers.add_parser("measure", help="Run repeated baseline/fault/recovery measurements")
    add_common_args(measure, include_out_dir=True)

    run = subparsers.add_parser("run", help="Run precheck then measurement")
    add_common_args(run, include_out_dir=True)

    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.command == "precheck":
        config = build_config(
            argparse.Namespace(
                out_dir=str(Path(args.out_csv).resolve().parent),
                meta_env=args.meta_env,
                flowset_mode=args.flowset_mode,
                repeats=args.repeats,
                ping_interval_sec=args.ping_interval_sec,
                pre_fault_sec=args.pre_fault_sec,
                measure_sec=args.measure_sec,
                ready_timeout_sec=args.ready_timeout_sec,
                settle_sec=args.settle_sec,
                strict_recovery=args.strict_recovery,
                recovery_restart_mode=args.recovery_restart_mode,
                recovery_observe_timeout_sec=args.recovery_observe_timeout_sec,
                frr_restart_jobs=args.frr_restart_jobs,
                ospfd_restart_jobs=args.ospfd_restart_jobs,
                baseline_hold_sec=args.baseline_hold_sec,
                phase_poll_sec=args.phase_poll_sec,
                status_log_sec=args.status_log_sec,
                do_precheck=args.do_precheck,
                dplane_nodes_mode=args.dplane_nodes_mode,
                dplane_sample_interval_sec=args.dplane_sample_interval_sec,
                dplane_post_restore_sec=args.dplane_post_restore_sec,
            )
        )
        controller = MeasurementController(config)
        controller.map_obs_pids()
        return controller.run_precheck(Path(args.out_csv).resolve())

    config = build_config(args)
    controller = MeasurementController(config)
    if args.command == "dplane":
        return controller.run_dplane_queue_probe()
    if args.command == "measure":
        controller.run_measurement()
        return 0
    return controller.run_full()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except MeasurementError as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(2)
