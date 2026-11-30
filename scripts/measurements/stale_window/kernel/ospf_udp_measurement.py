#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.request
from collections import defaultdict
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
SHARE_DIR = SCRIPT_DIR.parent / "share"
sys.path.insert(0, str(SHARE_DIR))
SHARE_RUNNER = SCRIPT_DIR.parent / "share" / "run_udp_canary_test.sh"

from mesh_topology import MeshTopology, wrap_next, wrap_prev


class MeasurementError(RuntimeError):
    pass


def env_text(name: str, default: str) -> str:
    return os.environ.get(name, default)


def env_int(name: str, default: int) -> int:
    return int(os.environ.get(name, str(default)))


def env_float(name: str, default: float) -> float:
    return float(os.environ.get(name, str(default)))


def env_bool(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name)
    if raw is None:
        return default
    return raw.strip().lower() not in {"", "0", "false", "no", "off"}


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


class KernelUDPMeasurement:
    def __init__(self, meta_env: Path, flowset_mode: str, out_dir: Path, repeats: int) -> None:
        self.meta_env = meta_env
        self.flowset_mode = flowset_mode
        self.out_dir = out_dir
        self.repeats = repeats
        self.meta = parse_meta_env(meta_env)
        self.topology_mode = self.meta.get("topology_mode", "preserved_ospf")
        self.fault_node_a = self._require_meta("fault_node_a")
        self.fault_node_b = self._require_meta("fault_node_b")
        self.fault_dev_a = self._require_meta("fault_dev_a")
        self.fault_dev_b = self._require_meta("fault_dev_b")
        self.mesh: MeshTopology | None = None
        if self.topology_mode == "mesh":
            self.mesh = MeshTopology.from_meta(meta_env)
            self.mesh_planes = self.mesh.mesh_planes
            self.mesh_sats = self.mesh.mesh_sats
            self.prefix = self.mesh.container_prefix
            self.obs_grid_rows = self.mesh_planes
            self.obs_grid_cols = self.mesh_sats
            self.obs_size = self.mesh_planes * self.mesh_sats
        else:
            self.obs_grid_rows = int(self._require_meta("obs_grid_rows"))
            self.obs_grid_cols = int(self._require_meta("obs_grid_cols"))
            self.obs_size = int(self._require_meta("obs_size"))
            self.prefix = self.fault_node_a.rsplit("-o", 1)[0]
        self._validate()

    def _require_meta(self, key: str) -> str:
        value = self.meta.get(key)
        if not value:
            raise MeasurementError(f"meta.env 缺少 {key}")
        return value

    def _validate(self) -> None:
        if os.geteuid() != 0:
            raise MeasurementError("请使用 root 运行。")
        for command in ("docker", "nsenter", "bash", "python3"):
            if shutil.which(command) is None:
                raise MeasurementError(f"缺少 {command}")
        if not SHARE_RUNNER.exists():
            raise MeasurementError(f"缺少共享 runner: {SHARE_RUNNER}")
        if self.topology_mode != "mesh" and (self.obs_grid_rows != 3 or self.obs_grid_cols != 22):
            raise MeasurementError(
                f"当前 UDP kernel wrapper 仅支持 3x22 观测域，收到 {self.obs_grid_rows}x{self.obs_grid_cols}"
            )
        self.out_dir.mkdir(parents=True, exist_ok=True)

    def node_idx(self, row: int, col: int) -> int:
        return (row - 1) * self.obs_grid_cols + col

    def node_name(self, idx: int | str) -> str:
        if self.topology_mode == "mesh":
            plane, sat = self.mesh_plane_sat(idx)
            return f"{self.prefix}S{plane}_{sat}"
        return f"{self.prefix}-o{int(idx)}"

    def loop_ip_for_obs(self, idx: int | str) -> str:
        if self.topology_mode == "mesh":
            plane, sat = self.mesh_plane_sat(idx)
            return f"10.{plane}.{sat}.1"
        return f"10.250.0.{int(idx)}"

    def mesh_node_idx(self, plane: int, sat: int) -> int:
        return (plane - 1) * self.mesh_sats + sat

    def mesh_plane_sat(self, idx: int | str) -> tuple[int, int]:
        value = int(idx)
        plane = (value - 1) // self.mesh_sats + 1
        sat = (value - 1) % self.mesh_sats + 1
        return plane, sat

    def mesh_flow_rows(self) -> list[dict[str, str]]:
        if self.mesh is None:
            raise MeasurementError("mesh topology is not initialized")

        center_plane = self.mesh.center_plane
        center_sat = self.mesh.center_sat
        next_plane = self.mesh.next_plane
        prev_plane = wrap_prev(center_plane, self.mesh_planes)
        prev_sat = self.mesh.prev_sat
        next_sat = self.mesh.next_sat

        specs = [
            ("fault_edge_lr", "fault_adjacent", self.mesh_node_idx(center_plane, center_sat), self.mesh_node_idx(next_plane, center_sat)),
            ("fault_edge_rl", "fault_adjacent", self.mesh_node_idx(next_plane, center_sat), self.mesh_node_idx(center_plane, center_sat)),
            ("fault_ring_a_lr", "fault_adjacent", self.mesh_node_idx(center_plane, prev_sat), self.mesh_node_idx(center_plane, next_sat)),
            ("fault_ring_a_rl", "fault_adjacent", self.mesh_node_idx(center_plane, next_sat), self.mesh_node_idx(center_plane, prev_sat)),
            ("fault_ring_b_lr", "fault_adjacent", self.mesh_node_idx(next_plane, prev_sat), self.mesh_node_idx(next_plane, next_sat)),
            ("fault_ring_b_rl", "fault_adjacent", self.mesh_node_idx(next_plane, next_sat), self.mesh_node_idx(next_plane, prev_sat)),
            ("fault_span_ud", "fault_adjacent", self.mesh_node_idx(prev_plane, center_sat), self.mesh_node_idx(next_plane, center_sat)),
            ("fault_span_du", "fault_adjacent", self.mesh_node_idx(next_plane, center_sat), self.mesh_node_idx(prev_plane, center_sat)),
        ]
        return self._rows_from_specs(specs)

    def _rows_from_specs(self, specs: list[tuple[str, str, int, int]]) -> list[dict[str, str]]:
        rows: list[dict[str, str]] = []
        for flow_id, category, src_node, dst_node in specs:
            rows.append(
                {
                    "flow_id": flow_id,
                    "category": category,
                    "src_node": str(src_node),
                    "dst_node": str(dst_node),
                    "src_name": self.node_name(src_node),
                    "dst_name": self.node_name(dst_node),
                    "src_ip": self.loop_ip_for_obs(src_node),
                    "dst_ip": self.loop_ip_for_obs(dst_node),
                }
            )
        return rows

    def apply_flow_id_filter(self, rows: list[dict[str, str]]) -> list[dict[str, str]]:
        filter_text = env_text("FLOW_ID_FILTER", "").strip()
        if not filter_text:
            return rows
        wanted = {item.strip() for item in filter_text.split(",") if item.strip()}
        filtered = [row for row in rows if row["flow_id"] in wanted]
        if not filtered:
            raise MeasurementError(f"FLOW_ID_FILTER 未匹配任何 flow: {filter_text}")
        return filtered

    def generate_flow_rows(self) -> list[dict[str, str]]:
        if self.topology_mode == "mesh":
            rows = self.mesh_flow_rows()
            if self.flowset_mode == "all":
                return self.apply_flow_id_filter(rows)
            if self.flowset_mode == "fault_adjacent":
                return self.apply_flow_id_filter(rows)
            if self.flowset_mode == "fault_edge_only":
                return self.apply_flow_id_filter([row for row in rows if row["flow_id"] in {"fault_edge_lr", "fault_edge_rl"}])
            raise MeasurementError(f"未知 FLOWSET_MODE={self.flowset_mode}，支持 all|fault_adjacent|fault_edge_only")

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
            ("midrow_lr", "midrow_long", mid_left, mid_right),
            ("midrow_rl", "midrow_long", mid_right, mid_left),
            ("toprow_lr", "outerrow_long", left_outer, right_outer),
            ("toprow_rl", "outerrow_long", right_outer, left_outer),
            ("botrow_lr", "outerrow_long", bottom_left, bottom_right),
            ("botrow_rl", "outerrow_long", bottom_right, bottom_left),
            ("diag_tl_br", "diagonal", left_outer, bottom_right),
            ("diag_br_tl", "diagonal", bottom_right, left_outer),
            ("diag_tr_bl", "diagonal", right_outer, bottom_left),
            ("diag_bl_tr", "diagonal", bottom_left, right_outer),
            ("vert_c11_dn", "center_vertical", self.node_idx(1, c1), self.node_idx(3, c1)),
            ("vert_c11_up", "center_vertical", self.node_idx(3, c1), self.node_idx(1, c1)),
            ("vert_c12_dn", "center_vertical", self.node_idx(1, c2), self.node_idx(3, c2)),
            ("vert_c12_up", "center_vertical", self.node_idx(3, c2), self.node_idx(1, c2)),
            ("fault_edge_lr", "fault_adjacent", self.node_idx(mid_row, c1), self.node_idx(mid_row, c2)),
            ("fault_edge_rl", "fault_adjacent", self.node_idx(mid_row, c2), self.node_idx(mid_row, c1)),
            ("fault_span_lr", "fault_adjacent", self.node_idx(mid_row, c1 - 1), self.node_idx(mid_row, c2 + 1)),
            ("fault_span_rl", "fault_adjacent", self.node_idx(mid_row, c2 + 1), self.node_idx(mid_row, c1 - 1)),
        ]

        rows = self._rows_from_specs(specs)
        if self.flowset_mode == "all":
            return self.apply_flow_id_filter(rows)
        if self.flowset_mode == "fault_adjacent":
            return self.apply_flow_id_filter([row for row in rows if row["category"] == "fault_adjacent"])
        if self.flowset_mode == "fault_edge_only":
            return self.apply_flow_id_filter([row for row in rows if row["flow_id"] in {"fault_edge_lr", "fault_edge_rl"}])
        raise MeasurementError(f"未知 FLOWSET_MODE={self.flowset_mode}，支持 all|fault_adjacent|fault_edge_only")

    def trace_target_nodes(self, rows: list[dict[str, str]]) -> list[str]:
        if not env_bool("PATH_TRACE", False):
            return []
        if self.topology_mode != "mesh":
            names = {row["src_name"] for row in rows}
            names.update(row["dst_name"] for row in rows)
            return sorted(names)

        planes: list[int] = []
        sats: list[int] = []
        for row in rows:
            for node_key in ("src_node", "dst_node"):
                plane, sat = self.mesh_plane_sat(row[node_key])
                planes.append(plane)
                sats.append(sat)
        min_plane = min(planes)
        max_plane = max(planes)
        min_sat = min(sats)
        max_sat = max(sats)
        nodes: list[str] = []
        for plane in range(min_plane, max_plane + 1):
            for sat in range(min_sat, max_sat + 1):
                nodes.append(self.node_name(self.mesh_node_idx(plane, sat)))
        return nodes

    def run_command(self, args: list[str], *, env: dict[str, str] | None = None) -> str:
        result = subprocess.run(args, text=True, capture_output=True, check=False, env=env)
        if result.returncode != 0:
            detail = (result.stderr or result.stdout or "").strip()
            raise MeasurementError(f"命令失败: {' '.join(args)}; {detail}")
        return result.stdout

    # #region debug-point A:report
    def _debug_report(self, hypothesis_id: str, location: str, msg: str, data: dict[str, object]) -> None:
        env_path = Path(".dbg/kernel-baseline-drift.env")
        debug_url = "http://127.0.0.1:7777/event"
        session_id = "kernel-baseline-drift"
        run_id = env_text("DEBUG_RUN_ID", "pre-fix")
        try:
            content = env_path.read_text(encoding="utf-8")
            for line in content.splitlines():
                if line.startswith("DEBUG_SERVER_URL="):
                    debug_url = line.split("=", 1)[1].strip() or debug_url
                elif line.startswith("DEBUG_SESSION_ID="):
                    session_id = line.split("=", 1)[1].strip() or session_id
        except Exception:
            pass
        try:
            payload = json.dumps(
                {
                    "sessionId": session_id,
                    "runId": run_id,
                    "hypothesisId": hypothesis_id,
                    "location": location,
                    "msg": msg,
                    "data": data,
                    "ts": int(time.time() * 1000),
                }
            ).encode()
            urllib.request.urlopen(
                urllib.request.Request(debug_url, data=payload, headers={"Content-Type": "application/json"}),
                timeout=1.0,
            ).read()
        except Exception:
            pass

    def _debug_ns_output(self, pid: str, command: list[str]) -> str:
        try:
            result = subprocess.run(
                ["nsenter", "-t", pid, "-n", *command],
                text=True,
                capture_output=True,
                check=False,
            )
            output = (result.stdout or result.stderr or "").strip()
            return output[:4000]
        except Exception as exc:
            return f"<debug-snapshot-error: {exc}>"
    # #endregion

    def docker_pid(self, node: str) -> str:
        pid = self.run_command(["docker", "inspect", "-f", "{{.State.Pid}}", node]).strip()
        if not pid.isdigit() or int(pid) <= 1:
            raise MeasurementError(f"无法获取容器 PID: {node}")
        return pid

    def route_dev_for(self, src_pid: str, src_ip: str, dst_ip: str) -> str:
        cmd = ["nsenter", "-t", src_pid, "-n", "ip", "route", "get", dst_ip, "from", src_ip]
        try:
            out = self.run_command(cmd).strip()
        except MeasurementError as exc:
            # #region debug-point B:route-lookup-failed
            self._debug_report(
                "B",
                "ospf_udp_measurement.py:route_dev_for",
                "[DEBUG] route lookup failed",
                {
                    "src_pid": src_pid,
                    "src_ip": src_ip,
                    "dst_ip": dst_ip,
                    "error": str(exc),
                    "links_brief": self._debug_ns_output(src_pid, ["ip", "-br", "link"]),
                    "routes": self._debug_ns_output(src_pid, ["ip", "route", "show"]),
                    "neighbors": self._debug_ns_output(src_pid, ["ip", "neigh", "show"]),
                },
            )
            # #endregion
            raise
        tokens = out.split()
        for idx, token in enumerate(tokens[:-1]):
            if token == "dev":
                # #region debug-point C:route-lookup-ok
                self._debug_report(
                    "C",
                    "ospf_udp_measurement.py:route_dev_for",
                    "[DEBUG] route lookup succeeded",
                    {"src_pid": src_pid, "src_ip": src_ip, "dst_ip": dst_ip, "route_get": out, "dev": tokens[idx + 1]},
                )
                # #endregion
                return tokens[idx + 1]
        raise MeasurementError(f"无法解析 route dev: {out}")

    def wait_route_dev(self, src_pid: str, src_ip: str, dst_ip: str, expected_dev: str) -> None:
        timeout_sec = env_float("FLOW_BASELINE_READY_TIMEOUT_SEC", 90.0)
        poll_sec = env_float("FLOW_BASELINE_POLL_SEC", 1.0)
        deadline = time.monotonic() + timeout_sec
        last_dev = ""
        while True:
            try:
                last_dev = self.route_dev_for(src_pid, src_ip, dst_ip)
            except MeasurementError:
                last_dev = ""
            if last_dev == expected_dev:
                return
            if time.monotonic() >= deadline:
                raise MeasurementError(
                    f"baseline route not restored for {dst_ip}: expected {expected_dev} got {last_dev or 'none'}"
                )
            time.sleep(poll_sec)

    def wait_any_route_dev(self, src_pid: str, src_ip: str, dst_ip: str) -> str:
        timeout_sec = env_float("FLOW_BASELINE_READY_TIMEOUT_SEC", 90.0)
        poll_sec = env_float("FLOW_BASELINE_POLL_SEC", 1.0)
        stable_polls = max(1, env_int("FLOW_BASELINE_STABLE_POLLS", 2))
        deadline = time.monotonic() + timeout_sec
        last_dev = ""
        stable_count = 0
        while True:
            try:
                current_dev = self.route_dev_for(src_pid, src_ip, dst_ip)
            except MeasurementError:
                current_dev = ""
            if current_dev:
                if current_dev == last_dev:
                    stable_count += 1
                else:
                    last_dev = current_dev
                    stable_count = 1
                if stable_count >= stable_polls:
                    return current_dev
            else:
                last_dev = ""
                stable_count = 0
            if time.monotonic() >= deadline:
                raise MeasurementError(
                    f"baseline route not ready for {dst_ip}: last_seen_dev={last_dev or 'none'} stable_polls={stable_count}/{stable_polls}"
                )
            time.sleep(poll_sec)

    def restore_cmd(self) -> str:
        return (
            f"nsenter -t {self.docker_pid(self.fault_node_a)} -n ip link set {self.fault_dev_a} up && "
            f"nsenter -t {self.docker_pid(self.fault_node_b)} -n ip link set {self.fault_dev_b} up"
        )

    def trigger_cmd(self) -> str:
        # trigger_start_ns must be recorded inside the fault-injection command
        # itself (before the `ip link down` calls), not by the orchestration
        # layer, so it excludes docker/nsenter dispatch overhead. This mirrors
        # fibypass/fault_kcorridor.sh's TRIGGER_PRIME_CMD contract.
        write_trigger_start = (
            'python3 -c "import json, time; '
            'print(json.dumps({\'trigger_start_ns\': time.monotonic_ns()}))" '
            '>"$OUTDIR/trigger_times.json"'
        )
        return (
            f"{write_trigger_start} && "
            f"nsenter -t {self.docker_pid(self.fault_node_a)} -n ip link set {self.fault_dev_a} down && "
            f"nsenter -t {self.docker_pid(self.fault_node_b)} -n ip link set {self.fault_dev_b} down"
        )

    def run_single_flow(
        self,
        run_dir: Path,
        row: dict[str, str],
        flow_index: int,
        trace_targets: list[str],
    ) -> dict[str, str]:
        flow_dir = run_dir / row["flow_id"]
        flow_dir.mkdir(parents=True, exist_ok=True)
        # #region debug-point D:flow-start
        self._debug_report(
            "D",
            "ospf_udp_measurement.py:run_single_flow:start",
            "[DEBUG] starting flow",
            {
                "run_dir": str(run_dir),
                "flow_id": row["flow_id"],
                "src_name": row["src_name"],
                "dst_name": row["dst_name"],
                "src_ip": row["src_ip"],
                "dst_ip": row["dst_ip"],
                "flow_index": flow_index,
            },
        )
        # #endregion

        restore_cmd = self.restore_cmd()
        self.run_command(["bash", "-lc", restore_cmd])
        src_pid = self.docker_pid(row["src_name"])
        dst_pid = self.docker_pid(row["dst_name"])
        if row["flow_id"] == "fault_edge_lr":
            old_if = self.fault_dev_a
        elif row["flow_id"] == "fault_edge_rl":
            old_if = self.fault_dev_b
        else:
            old_if = self.wait_any_route_dev(src_pid, row["src_ip"], row["dst_ip"])
        self.wait_route_dev(src_pid, row["src_ip"], row["dst_ip"], old_if)
        port = int(env_text("UDP_PORT_BASE", "43000")) + flow_index

        env = os.environ.copy()
        env["RESET_BASELINE_CMD"] = restore_cmd
        env["TRIGGER_CMD"] = self.trigger_cmd()
        env["ROUTE_CHECK_IF"] = old_if
        if trace_targets:
            env["TRACE_TARGET_NODES"] = ",".join(trace_targets)
        self.run_command(
            [
                "bash",
                str(SHARE_RUNNER),
                str(flow_dir),
                src_pid,
                dst_pid,
                row["src_ip"],
                row["dst_ip"],
                str(port),
                str(port),
                old_if,
            ],
            env=env,
        )
        snapshot = json.loads((flow_dir / "udp_canary_snapshot.json").read_text(encoding="utf-8"))
        metrics = snapshot.get("metrics_ms", {})
        receiver_recovery = snapshot.get("receiver_recovery", {})
        fixed_window = receiver_recovery.get("fixed_window_loss") or {}
        # #region debug-point E:flow-finished
        self._debug_report(
            "D",
            "ospf_udp_measurement.py:run_single_flow:end",
            "[DEBUG] finished flow",
            {
                "run_dir": str(run_dir),
                "flow_id": row["flow_id"],
                "old_if": old_if,
                "recovered_packets": snapshot.get("recovered_path", {}).get("packets", 0),
                "trigger_to_recovered_first_ms": metrics.get("trigger_to_recovered_first_ms"),
                "fixed_window_loss_rate_pct": fixed_window.get("loss_rate_pct"),
            },
        )
        # #endregion
        return {
            "status": "ok",
            "flow_id": row["flow_id"],
            "category": row["category"],
            "src_node": row["src_name"],
            "dst_node": row["dst_name"],
            "src_ip": row["src_ip"],
            "dst_ip": row["dst_ip"],
            "old_if": old_if,
            "flow_dir": str(flow_dir),
            "old_packets": str(snapshot.get("old_path", {}).get("packets", 0)),
            "recovered_packets": str(snapshot.get("recovered_path", {}).get("packets", 0)),
            "blackhole_first_ms": self._fmt(metrics.get("blackhole_first_ms", metrics.get("old_last_to_recovered_first_ms"))),
            "blackhole_stable_ms": self._fmt(metrics.get("blackhole_stable_ms", metrics.get("old_last_to_recovered_stable_ms"))),
            "old_last_to_recovered_first_ms": self._fmt(metrics.get("old_last_to_recovered_first_ms")),
            "old_last_to_recovered_stable_ms": self._fmt(metrics.get("old_last_to_recovered_stable_ms")),
            "trigger_to_recovered_first_estimate_ms": self._fmt(
                metrics.get("trigger_to_recovered_first_estimate_ms", metrics.get("trigger_to_recovered_first_ms"))
            ),
            "trigger_to_recovered_stable_estimate_ms": self._fmt(
                metrics.get("trigger_to_recovered_stable_estimate_ms", metrics.get("trigger_to_recovered_stable_ms"))
            ),
            "trigger_to_recovered_first_ms": self._fmt(metrics.get("trigger_to_recovered_first_ms")),
            "trigger_to_recovered_stable_ms": self._fmt(metrics.get("trigger_to_recovered_stable_ms")),
            "receiver_packets": str(receiver_recovery.get("receiver_packets", "")),
            "receiver_observed_gap": "1" if receiver_recovery.get("observed_gap") else "0",
            "receiver_gap_threshold_ms": self._fmt(receiver_recovery.get("gap_threshold_ms")),
            "receiver_gap_duration_ms": self._fmt(receiver_recovery.get("gap_duration_ms")),
            "receiver_first_recovered_seq": str(receiver_recovery.get("first_recovered_seq", "")),
            "receiver_stable_recovered_seq": str(receiver_recovery.get("stable_recovered_seq", "")),
            "recovery_seq_trace": str(receiver_recovery.get("recovery_seq_trace", "")),
            "fixed_window_pre_ms": self._fmt(fixed_window.get("pre_ms")),
            "fixed_window_post_ms": self._fmt(fixed_window.get("post_ms")),
            "fixed_window_window_source": str(fixed_window.get("window_source", "")),
            "fixed_window_planned_packets": str(fixed_window.get("planned_packets", "")),
            "fixed_window_received_packets": str(fixed_window.get("received_packets", "")),
            "fixed_window_loss_packets": str(fixed_window.get("loss_packets", "")),
            "fixed_window_loss_rate_pct": self._fmt(fixed_window.get("loss_rate_pct")),
        }


    @staticmethod
    def _fmt(value: object) -> str:
        if value is None or value == "":
            return ""
        return f"{float(value):.6f}"

    def write_flowset(self, path: Path, rows: list[dict[str, str]]) -> None:
        with path.open("w", newline="", encoding="utf-8") as fh:
            writer = csv.DictWriter(
                fh,
                fieldnames=["flow_id", "category", "src_node", "dst_node", "src_name", "dst_name", "src_ip", "dst_ip"],
            )
            writer.writeheader()
            writer.writerows(rows)

    def run_once(self, run_dir: Path) -> list[dict[str, str]]:
        run_dir.mkdir(parents=True, exist_ok=True)
        rows = self.generate_flow_rows()
        trace_targets = self.trace_target_nodes(rows)
        self.write_flowset(run_dir / "flowset.csv", rows)
        per_flow: list[dict[str, str]] = []
        for idx, row in enumerate(rows):
            per_flow.append(self.run_single_flow(run_dir, row, idx, trace_targets))
        return per_flow

    def command_run(self) -> int:
        run_dir = self.out_dir / "run_001"
        per_flow = self.run_once(run_dir)
        self.write_per_flow_csv(self.out_dir / "per_flow_udp.csv", per_flow, include_repeat=False)
        self.write_stability_csv(self.out_dir / "flow_stability_summary.csv", per_flow, include_repeat=False)
        return 0

    def command_measure(self) -> int:
        all_rows: list[dict[str, str]] = []
        for repeat in range(1, self.repeats + 1):
            run_dir = self.out_dir / f"run_{repeat:03d}"
            for row in self.run_once(run_dir):
                all_rows.append({"repeat": str(repeat), **row})
        self.write_per_flow_csv(self.out_dir / "all_repeats_per_flow.csv", all_rows, include_repeat=True)
        self.write_stability_csv(self.out_dir / "flow_stability_summary.csv", all_rows, include_repeat=True)
        return 0

    def write_per_flow_csv(self, path: Path, rows: list[dict[str, str]], *, include_repeat: bool) -> None:
        fieldnames = []
        if include_repeat:
            fieldnames.append("repeat")
        fieldnames.extend(
            [
                "status",
                "flow_id",
                "category",
                "src_node",
                "dst_node",
                "src_ip",
                "dst_ip",
                "old_if",
                "old_packets",
                "recovered_packets",
                "blackhole_first_ms",
                "blackhole_stable_ms",
                "old_last_to_recovered_first_ms",
                "old_last_to_recovered_stable_ms",
                "trigger_to_recovered_first_estimate_ms",
                "trigger_to_recovered_stable_estimate_ms",
                "trigger_to_recovered_first_ms",
                "trigger_to_recovered_stable_ms",
                "receiver_packets",
                "receiver_observed_gap",
                "receiver_gap_threshold_ms",
                "receiver_gap_duration_ms",
                "receiver_first_recovered_seq",
                "receiver_stable_recovered_seq",
                "recovery_seq_trace",
                "fixed_window_pre_ms",
                "fixed_window_post_ms",
                "fixed_window_window_source",
                "fixed_window_planned_packets",
                "fixed_window_received_packets",
                "fixed_window_loss_packets",
                "fixed_window_loss_rate_pct",
                "flow_dir",
            ]
        )
        with path.open("w", newline="", encoding="utf-8") as fh:
            writer = csv.DictWriter(fh, fieldnames=fieldnames)
            writer.writeheader()
            writer.writerows(rows)

    def write_stability_csv(self, path: Path, rows: list[dict[str, str]], *, include_repeat: bool) -> None:
        grouped: dict[str, list[dict[str, str]]] = defaultdict(list)
        for row in rows:
            grouped[row["flow_id"]].append(row)
        with path.open("w", newline="", encoding="utf-8") as fh:
            writer = csv.writer(fh)
            writer.writerow(
                [
                    "flow_id",
                    "category",
                    "sample_count",
                    "valid_recovery_count",
                    "avg_blackhole_first_ms",
                    "max_blackhole_first_ms",
                    "avg_blackhole_stable_ms",
                    "max_blackhole_stable_ms",
                    "avg_trigger_to_recovered_first_estimate_ms",
                    "max_trigger_to_recovered_first_estimate_ms",
                    "avg_trigger_to_recovered_stable_estimate_ms",
                    "max_trigger_to_recovered_stable_estimate_ms",
                    "avg_fixed_window_loss_rate_pct",
                    "max_fixed_window_loss_rate_pct",
                ]
            )
            for flow_id in sorted(grouped):
                vals = grouped[flow_id]
                blackhole_firsts = [float(row["blackhole_first_ms"]) for row in vals if row["blackhole_first_ms"]]
                blackhole_stables = [float(row["blackhole_stable_ms"]) for row in vals if row["blackhole_stable_ms"]]
                estimate_firsts = [
                    float(row["trigger_to_recovered_first_estimate_ms"])
                    for row in vals
                    if row["trigger_to_recovered_first_estimate_ms"]
                ]
                estimate_stables = [
                    float(row["trigger_to_recovered_stable_estimate_ms"])
                    for row in vals
                    if row["trigger_to_recovered_stable_estimate_ms"]
                ]
                fixed_window_loss_rates = [
                    float(row["fixed_window_loss_rate_pct"]) for row in vals if row["fixed_window_loss_rate_pct"]
                ]
                writer.writerow(
                    [
                        flow_id,
                        vals[0]["category"],
                        len(vals) if include_repeat else 1,
                        len(estimate_firsts) if include_repeat else (1 if estimate_firsts else 0),
                        self._fmt(sum(blackhole_firsts) / len(blackhole_firsts)) if blackhole_firsts else "",
                        self._fmt(max(blackhole_firsts)) if blackhole_firsts else "",
                        self._fmt(sum(blackhole_stables) / len(blackhole_stables)) if blackhole_stables else "",
                        self._fmt(max(blackhole_stables)) if blackhole_stables else "",
                        self._fmt(sum(estimate_firsts) / len(estimate_firsts)) if estimate_firsts else "",
                        self._fmt(max(estimate_firsts)) if estimate_firsts else "",
                        self._fmt(sum(estimate_stables) / len(estimate_stables)) if estimate_stables else "",
                        self._fmt(max(estimate_stables)) if estimate_stables else "",
                        self._fmt(sum(fixed_window_loss_rates) / len(fixed_window_loss_rates))
                        if fixed_window_loss_rates
                        else "",
                        self._fmt(max(fixed_window_loss_rates)) if fixed_window_loss_rates else "",
                    ]
                )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Kernel stale-window UDP measurement wrapper.")
    sub = parser.add_subparsers(dest="command", required=True)

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--out-dir", required=True)
    common.add_argument("--meta-env", required=True)
    common.add_argument("--flowset-mode", default=env_text("FLOWSET_MODE", "fault_edge_only"))

    run = sub.add_parser("run", parents=[common])
    run.set_defaults(command_name="run")

    measure = sub.add_parser("measure", parents=[common])
    measure.add_argument("--repeats", type=int, default=env_int("REPEATS", 5))
    measure.set_defaults(command_name="measure")

    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    controller = KernelUDPMeasurement(
        meta_env=Path(args.meta_env).resolve(),
        flowset_mode=args.flowset_mode,
        out_dir=Path(args.out_dir).resolve(),
        repeats=getattr(args, "repeats", 1),
    )
    if args.command_name == "run":
        return controller.command_run()
    if args.command_name == "measure":
        return controller.command_measure()
    parser.error(f"unknown command {args.command}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
