#!/usr/bin/env python3
from __future__ import annotations

import argparse
import csv
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
SHARE_DIR = SCRIPT_DIR.parent / "share"
sys.path.insert(0, str(SHARE_DIR))

from ospf_udp_measurement import KernelUDPMeasurement, MeasurementError, env_float, env_int, env_text


TRACE_SETUP = SHARE_DIR / "setup_canary_trace_bpf.sh"
UDP_CANARY = SHARE_DIR / "udp_canary.py"
TRACE_INSPECT = SHARE_DIR / "inspect_canary_path_trace.py"
RECOVERY_FORMAT = SHARE_DIR / "format_canary_recovery.py"
RECEIVER_RECOVERY_INSPECT = SHARE_DIR / "inspect_udp_receiver_recovery.py"


class KernelPathTrace:
    def __init__(self, meta_env: Path, flowset_mode: str, out_dir: Path) -> None:
        self.helper = KernelUDPMeasurement(meta_env=meta_env, flowset_mode=flowset_mode, out_dir=out_dir, repeats=1)
        self.out_dir = out_dir
        self.trace_pin_path = env_text("TRACE_PIN_PATH", "/sys/fs/bpf/fpm_canary_trace")
        self.udp_port_base = env_int("UDP_PORT_BASE", 43000)
        self.pps = env_int("PPS", 1000)
        self.send_sec = env_float("SEND_SEC", 10.0)
        self.post_sec = env_float("POST_SEC", 2.0)
        self.prefault_sec = env_float("PREFAULT_SEC", 2.0)
        self.payload_len = env_int("PAYLOAD_LEN", 64)
        self.magic = int(env_text("CANARY_MAGIC", "0x43414e52"), 0)
        directions_raw = env_text("TRACE_DIRECTIONS", "ingress,egress")
        self.trace_directions = tuple(
            item.strip() for item in directions_raw.split(",") if item.strip() in {"ingress", "egress"}
        ) or ("egress",)
        recovery_ids = env_text("RECOVERY_FLOW_IDS", "fault_edge_lr,fault_edge_rl")
        self.recovery_flow_ids = {item.strip() for item in recovery_ids.split(",") if item.strip()}
        self.recovery_stable_required = env_int("RECOVERY_STABLE_REQUIRED", 3)
        self.receiver_stable_n = env_int("RECEIVER_STABLE_N", 5)
        self.receiver_min_gap_ms = env_float("RECEIVER_MIN_GAP_MS", 50.0)
        self.receiver_gap_factor = env_float("RECEIVER_GAP_FACTOR", 20.0)
        self.baseline_check_mode = env_text("BASELINE_CHECK_MODE", "path").strip().lower()
        if self.baseline_check_mode not in {"old_if", "path"}:
            raise MeasurementError(f"不支持的 BASELINE_CHECK_MODE: {self.baseline_check_mode}")
        default_baseline_manifest = self.out_dir / "baseline_manifest.json"
        if self.out_dir.name.startswith("run_"):
            default_baseline_manifest = self.out_dir.parent / "baseline_manifest.json"
        self.baseline_manifest_path = Path(
            env_text("BASELINE_MANIFEST_PATH", str(default_baseline_manifest))
        ).resolve()
        self.baseline_ready_timeout_sec = env_float("BASELINE_READY_TIMEOUT_SEC", 180.0)
        self.baseline_poll_sec = env_float("BASELINE_POLL_SEC", 1.0)
        snapshot_ids = env_text(
            "PREFAULT_ROUTE_SNAPSHOT_IDS",
            "fault_edge_lr,fault_edge_rl,fault_span_du",
        )
        self.prefault_route_snapshot_ids = {item.strip() for item in snapshot_ids.split(",") if item.strip()}
        self.running: list[subprocess.Popen[str]] = []

    def run_command(self, args: list[str], *, env: dict[str, str] | None = None) -> str:
        result = subprocess.run(args, text=True, capture_output=True, check=False, env=env)
        if result.returncode != 0:
            detail = (result.stderr or result.stdout or "").strip()
            raise MeasurementError(f"命令失败: {' '.join(args)}; {detail}")
        return result.stdout

    def route_get(self, pid: str, dst_ip: str, src_ip: str | None = None) -> tuple[str, str]:
        args = ["nsenter", "-t", pid, "-n", "ip", "route", "get", dst_ip]
        if src_ip:
            args.extend(["from", src_ip])
        raw = self.run_command(args).strip()
        route_dev = ""
        tokens = raw.split()
        for idx, token in enumerate(tokens):
            if token == "dev" and idx + 1 < len(tokens):
                route_dev = tokens[idx + 1]
                break
        if not route_dev and tokens and tokens[0] == "local":
            route_dev = "local"
        if not route_dev:
            raise MeasurementError(f"无法解析 route dev: {raw}")
        return raw, route_dev

    def route_dev_for_node(self, pid: str, dst_ip: str) -> tuple[str, str]:
        return self.route_get(pid, dst_ip)

    def prepare_rows(self, rows: list[dict[str, str]], baseline_manifest: dict[str, object]) -> list[dict[str, str]]:
        flow_baselines = {
            item["flow_id"]: item
            for item in baseline_manifest.get("flows", [])
            if isinstance(item, dict) and item.get("flow_id")
        }
        enriched: list[dict[str, str]] = []
        for idx, row in enumerate(rows):
            src_pid = self.helper.docker_pid(row["src_name"])
            dst_pid = self.helper.docker_pid(row["dst_name"])
            baseline_flow = flow_baselines.get(row["flow_id"])
            if not baseline_flow:
                raise MeasurementError(f"baseline manifest 缺少 flow: {row['flow_id']}")
            old_if = str(baseline_flow.get("initial_old_if", ""))
            if not old_if:
                raise MeasurementError(f"baseline manifest 缺少 initial_old_if: {row['flow_id']}")
            dst_ingress_ifname = self.peer_ifname(
                self.short_node_label(row["dst_name"]),
                self.short_node_label(row["src_name"]),
            )
            dst_ingress = self.iface_record_by_name(dst_pid, dst_ingress_ifname)
            port = self.udp_port_base + idx
            flow_dir = self.out_dir / row["flow_id"]
            flow_dir.mkdir(parents=True, exist_ok=True)
            enriched.append(
                {
                    **row,
                    "src_pid": src_pid,
                    "dst_pid": dst_pid,
                    "old_if": old_if,
                    "src_port": str(port),
                    "dst_port": str(port),
                    "flow_dir": str(flow_dir),
                    "dst_ingress_ifname": dst_ingress_ifname,
                    "dst_ingress_ifindex": str(dst_ingress[0]) if dst_ingress else "",
                }
            )
        return enriched

    def trace_target_nodes(self, rows: list[dict[str, str]]) -> list[str]:
        if self.helper.topology_mode != "mesh":
            names = {row["src_name"] for row in rows}
            names.update(row["dst_name"] for row in rows)
            return sorted(names)
        planes: list[int] = []
        sats: list[int] = []
        for row in rows:
            for node_key in ("src_node", "dst_node"):
                plane, sat = self.helper.mesh_plane_sat(row[node_key])
                planes.append(plane)
                sats.append(sat)
        min_plane = min(planes)
        max_plane = max(planes)
        min_sat = min(sats)
        max_sat = max(sats)
        # If the Manhattan region collapses into a line, widen it to 3 cells
        # so nearby detours around the fault edge are still observable.
        if min_plane == max_plane:
            min_plane = max(1, min_plane - 1)
            max_plane = min(self.helper.mesh_planes, max_plane + 1)
        if min_sat == max_sat:
            min_sat = max(1, min_sat - 1)
            max_sat = min(self.helper.mesh_sats, max_sat + 1)
        nodes: list[str] = []
        for plane in range(min_plane, max_plane + 1):
            for sat in range(min_sat, max_sat + 1):
                nodes.append(self.helper.node_name(self.helper.mesh_node_idx(plane, sat)))
        return nodes

    def list_iface_records(self, pid: str) -> list[tuple[int, str, str]]:
        out = self.run_command(["nsenter", "-t", pid, "-n", "ip", "-j", "link", "show"])
        payload = json.loads(out)
        rows: list[tuple[int, str, str]] = []
        for item in payload:
            name = item.get("ifname", "")
            if not name or name == "lo":
                continue
            rows.append((int(item.get("ifindex", 0)), name, item.get("address", "")))
        return rows

    def write_trace_targets(self, nodes: list[str]) -> None:
        (self.out_dir / "trace_target_nodes.txt").write_text("\n".join(nodes) + "\n", encoding="utf-8")
        with (self.out_dir / "trace_targets.tsv").open("w", encoding="utf-8") as fh:
            for node in nodes:
                pid = self.helper.docker_pid(node)
                for ifindex, ifname, mac in self.list_iface_records(pid):
                    fh.write(f"{node}\t{pid}\t{ifindex}\t{ifname}\t{mac}\n")

    def iface_record_by_name(self, pid: str, ifname: str) -> tuple[int, str, str] | None:
        for record in self.list_iface_records(pid):
            if record[1] == ifname:
                return record
        return None

    @staticmethod
    def peer_ifname(local_node: str, remote_node: str) -> str:
        return f"v{local_node}_{remote_node}"

    @staticmethod
    def short_node_label(node_name: str) -> str:
        return node_name.rsplit("-", 1)[-1]

    def full_node_name_from_short(self, short_label: str, nodes: list[str]) -> str | None:
        for node in nodes:
            if self.short_node_label(node) == short_label:
                return node
        if self.helper.topology_mode == "mesh":
            return f"kernel-mesh-{short_label}"
        return None

    def peer_node_from_ifname(self, local_node: str, ifname: str, nodes: list[str]) -> str | None:
        local_short = self.short_node_label(local_node)
        prefix = f"v{local_short}_"
        if not ifname.startswith(prefix):
            return None
        remote_short = ifname[len(prefix) :]
        return self.full_node_name_from_short(remote_short, nodes)

    def target_interfaces(self) -> list[tuple[str, str]]:
        tsv = self.out_dir / "trace_targets.tsv"
        targets: list[tuple[str, str]] = []
        for raw in tsv.read_text(encoding="utf-8").splitlines():
            if not raw.strip():
                continue
            _, pid, _, ifname, _ = raw.split("\t")
            if ifname == "dummy0":
                continue
            targets.append((pid, ifname))
        return targets

    def filter_show(self, pid: str, ifname: str, direction: str) -> str:
        return subprocess.run(
            ["nsenter", "-t", pid, "-n", "tc", "filter", "show", "dev", ifname, direction],
            text=True,
            capture_output=True,
            check=False,
        ).stdout

    def verify_trace_filter(self, pid: str, ifname: str, direction: str) -> None:
        output = self.filter_show(pid, ifname, direction)
        if "name canary_trace_cl" not in output:
            raise MeasurementError(f"trace filter 未挂载成功: pid={pid} if={ifname} dir={direction}")

    def attach_trace_filters(self) -> None:
        seen_qdisc: set[tuple[str, str]] = set()
        for pid, ifname in self.target_interfaces():
            if (pid, ifname) not in seen_qdisc:
                seen_qdisc.add((pid, ifname))
                subprocess.run(
                    ["nsenter", "-t", pid, "-n", "tc", "qdisc", "add", "dev", ifname, "clsact"],
                    text=True,
                    capture_output=True,
                    check=False,
                )
            for direction in self.trace_directions:
                subprocess.run(
                    ["nsenter", "-t", pid, "-n", "tc", "filter", "delete", "dev", ifname, direction, "pref", "20"],
                    text=True,
                    capture_output=True,
                    check=False,
                )
                self.run_command(
                    [
                        "nsenter",
                        "-t",
                        pid,
                        "-n",
                        "tc",
                        "filter",
                        "replace",
                        "dev",
                        ifname,
                        direction,
                        "pref",
                        "20",
                        "bpf",
                        "da",
                        "object-pinned",
                        f"{self.trace_pin_path}/prog",
                    ]
                )
                self.verify_trace_filter(pid, ifname, direction)

    @staticmethod
    def _pack_trace_key_hex(src_ip: str, dst_ip: str, src_port: str, dst_port: str) -> str:
        payload = struct.pack(
            "<IIHH",
            struct.unpack("<I", socket.inet_aton(src_ip))[0],
            struct.unpack("<I", socket.inet_aton(dst_ip))[0],
            int(src_port),
            int(dst_port),
        )
        return " ".join(f"{b:02x}" for b in payload)

    def _pack_trace_value_hex(self) -> str:
        payload = struct.pack("<III", 1, 2, self.magic)
        return " ".join(f"{b:02x}" for b in payload)

    @staticmethod
    def _pack_trace_ip_key_hex(src_ip: str, dst_ip: str) -> str:
        payload = struct.pack(
            "<II",
            struct.unpack("<I", socket.inet_aton(src_ip))[0],
            struct.unpack("<I", socket.inet_aton(dst_ip))[0],
        )
        return " ".join(f"{b:02x}" for b in payload)

    @staticmethod
    def _pack_trace_debug_value_hex() -> str:
        # Keep the debug value layout simple: 11 x u64 zero-initialized counters/fields.
        payload = struct.pack("<" + ("Q" * 11), *([0] * 11))
        return " ".join(f"{b:02x}" for b in payload)

    @staticmethod
    def _pack_trace_if_key_hex(ifindex: int) -> str:
        payload = struct.pack("<I", int(ifindex))
        return " ".join(f"{b:02x}" for b in payload)

    @staticmethod
    def _pack_trace_if_debug_value_hex() -> str:
        payload = struct.pack("<" + ("Q" * 7), *([0] * 7))
        return " ".join(f"{b:02x}" for b in payload)

    def _pack_recovery_config_value_hex(self, baseline_ifindex: int, trigger_start_ns: int) -> str:
        payload = struct.pack(
            "<QQQQ",
            1,
            int(baseline_ifindex),
            int(self.recovery_stable_required),
            int(trigger_start_ns),
        )
        return " ".join(f"{b:02x}" for b in payload)

    def configure_trace(self, rows: list[dict[str, str]]) -> None:
        env = os.environ.copy()
        env["PIN_PATH"] = self.trace_pin_path
        self.run_command(["bash", str(TRACE_SETUP)], env=env)
        debug_value_hex = self._pack_trace_debug_value_hex().split()
        if_debug_value_hex = self._pack_trace_if_debug_value_hex().split()
        seen_ip_pairs: set[tuple[str, str]] = set()
        seen_ifindices: set[int] = set()
        targets_tsv = self.out_dir / "trace_targets.tsv"
        for raw in targets_tsv.read_text(encoding="utf-8").splitlines():
            if not raw.strip():
                continue
            _, _, ifindex, ifname, _ = raw.split("\t")
            if ifname == "dummy0":
                continue
            ifindex_int = int(ifindex)
            if ifindex_int in seen_ifindices:
                continue
            seen_ifindices.add(ifindex_int)
            self.run_command(
                [
                    "bpftool",
                    "map",
                    "update",
                    "pinned",
                    f"{self.trace_pin_path}/canary_trace_if_debug_map",
                    "key",
                    "hex",
                    *self._pack_trace_if_key_hex(ifindex_int).split(),
                    "value",
                    "hex",
                    *if_debug_value_hex,
                ]
            )
        for row in rows:
            key_hex = self._pack_trace_key_hex(row["src_ip"], row["dst_ip"], row["src_port"], row["dst_port"])
            self.run_command(
                [
                    "bpftool",
                    "map",
                    "update",
                    "pinned",
                    f"{self.trace_pin_path}/canary_trace_config_map",
                    "key",
                    "hex",
                    *key_hex.split(),
                    "value",
                    "hex",
                    *self._pack_trace_value_hex().split(),
                ]
            )
            ip_pair = (row["src_ip"], row["dst_ip"])
            if ip_pair not in seen_ip_pairs:
                seen_ip_pairs.add(ip_pair)
                ip_key_hex = self._pack_trace_ip_key_hex(*ip_pair)
                self.run_command(
                    [
                        "bpftool",
                        "map",
                        "update",
                        "pinned",
                        f"{self.trace_pin_path}/canary_trace_ip_debug_map",
                        "key",
                        "hex",
                        *ip_key_hex.split(),
                        "value",
                        "hex",
                        *debug_value_hex,
                    ]
                )
            self.run_command(
                [
                    "bpftool",
                    "map",
                    "update",
                    "pinned",
                    f"{self.trace_pin_path}/canary_trace_flow_debug_map",
                    "key",
                    "hex",
                    *key_hex.split(),
                    "value",
                    "hex",
                    *debug_value_hex,
                ]
            )

    def configure_recovery(self, rows: list[dict[str, str]], trigger_start_ns: int) -> None:
        for row in rows:
            if row["flow_id"] not in self.recovery_flow_ids:
                continue
            if not row.get("dst_ingress_ifindex"):
                continue
            key_hex = self._pack_trace_key_hex(row["src_ip"], row["dst_ip"], row["src_port"], row["dst_port"])
            value_hex = self._pack_recovery_config_value_hex(
                int(row["dst_ingress_ifindex"]),
                trigger_start_ns,
            )
            self.run_command(
                [
                    "bpftool",
                    "map",
                    "update",
                    "pinned",
                    f"{self.trace_pin_path}/canary_trace_recovery_config_map",
                    "key",
                    "hex",
                    *key_hex.split(),
                    "value",
                    "hex",
                    *value_hex.split(),
                ]
            )

    def write_flowset(self, rows: list[dict[str, str]]) -> None:
        with (self.out_dir / "flowset.csv").open("w", newline="", encoding="utf-8") as fh:
            writer = csv.DictWriter(
                fh,
                fieldnames=[
                    "flow_id",
                    "category",
                    "src_ip",
                    "dst_ip",
                    "src_port",
                    "dst_port",
                    "old_if",
                    "src_node",
                    "dst_node",
                ],
            )
            writer.writeheader()
            for row in rows:
                writer.writerow(
                    {
                        "flow_id": row["flow_id"],
                        "category": row["category"],
                        "src_ip": row["src_ip"],
                        "dst_ip": row["dst_ip"],
                        "src_port": row["src_port"],
                        "dst_port": row["dst_port"],
                        "old_if": row["old_if"],
                        "src_node": row["src_name"],
                        "dst_node": row["dst_name"],
                    }
                )

    def capture_node_route_devs(self, nodes: list[str], dst_ip: str) -> list[dict[str, object]]:
        snapshots: list[dict[str, object]] = []
        for node in nodes:
            pid = self.helper.docker_pid(node)
            raw, route_dev = self.route_dev_for_node(pid, dst_ip)
            snapshots.append(
                {
                    "node": node,
                    "pid": int(pid),
                    "route_dev": route_dev,
                    "raw": raw,
                }
            )
        return snapshots

    def reconstruct_route_path(
        self,
        src_name: str,
        dst_name: str,
        node_route_devs: dict[str, str],
        nodes: list[str],
    ) -> list[str]:
        path: list[str] = []
        current = src_name
        visited: set[str] = set()
        hop_limit = len(nodes) + 1
        while current != dst_name:
            if current in visited:
                raise MeasurementError(f"路径重建出现环路: {src_name} -> {dst_name}")
            visited.add(current)
            route_dev = node_route_devs.get(current, "")
            if not route_dev or route_dev == "local":
                raise MeasurementError(f"路径重建失败: {current} 到 {dst_name} 没有可用 egress 接口")
            path.append(f"{current}:{route_dev}")
            next_node = self.peer_node_from_ifname(current, route_dev, nodes)
            if not next_node:
                raise MeasurementError(f"路径重建失败: {current}:{route_dev} 不在 trace 区域内")
            current = next_node
            if len(path) > hop_limit:
                raise MeasurementError(f"路径重建超过 hop 上限: {src_name} -> {dst_name}")
        return path

    def capture_baseline_manifest(self, rows: list[dict[str, str]], trace_targets: list[str]) -> dict[str, object]:
        payload = {
            "captured_at_ns": time.monotonic_ns(),
            "baseline_check_mode": self.baseline_check_mode,
            "trace_target_nodes": trace_targets,
            "flows": [],
        }
        for row in rows:
            src_pid = self.helper.docker_pid(row["src_name"])
            dst_pid = self.helper.docker_pid(row["dst_name"])
            src_raw, old_if = self.route_get(src_pid, row["dst_ip"], row["src_ip"])
            node_routes = self.capture_node_route_devs(trace_targets, row["dst_ip"])
            node_route_devs = {item["node"]: str(item["route_dev"]) for item in node_routes}
            baseline_path = self.reconstruct_route_path(
                row["src_name"],
                row["dst_name"],
                node_route_devs,
                trace_targets,
            )
            payload["flows"].append(
                {
                    "flow_id": row["flow_id"],
                    "category": row["category"],
                    "src_name": row["src_name"],
                    "dst_name": row["dst_name"],
                    "src_ip": row["src_ip"],
                    "dst_ip": row["dst_ip"],
                    "src_pid": int(src_pid),
                    "dst_pid": int(dst_pid),
                    "initial_old_if": old_if,
                    "initial_route_get_raw": src_raw,
                    "node_route_devs": node_routes,
                    "baseline_path": baseline_path,
                }
            )
        self.baseline_manifest_path.parent.mkdir(parents=True, exist_ok=True)
        self.baseline_manifest_path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        return payload

    def validate_baseline_manifest(self, rows: list[dict[str, str]], trace_targets: list[str], manifest: dict[str, object]) -> None:
        manifest_nodes = manifest.get("trace_target_nodes")
        if manifest_nodes != trace_targets:
            raise MeasurementError("baseline manifest 的 trace_target_nodes 与当前实验不一致")
        expected_flows = {row["flow_id"] for row in rows}
        actual_flows = {
            str(item.get("flow_id"))
            for item in manifest.get("flows", [])
            if isinstance(item, dict) and item.get("flow_id")
        }
        if expected_flows != actual_flows:
            raise MeasurementError("baseline manifest 的 flow 集合与当前实验不一致")

    def ensure_baseline_manifest(self, rows: list[dict[str, str]], trace_targets: list[str]) -> dict[str, object]:
        if self.baseline_manifest_path.exists():
            payload = json.loads(self.baseline_manifest_path.read_text(encoding="utf-8"))
            self.validate_baseline_manifest(rows, trace_targets, payload)
            return payload
        self.run_command(["bash", "-lc", self.helper.restore_cmd()])
        return self.capture_baseline_manifest(rows, trace_targets)

    def evaluate_baseline_state(self, rows: list[dict[str, str]], baseline_manifest: dict[str, object]) -> dict[str, object]:
        trace_targets = list(baseline_manifest.get("trace_target_nodes", []))
        flow_baselines = {
            item["flow_id"]: item
            for item in baseline_manifest.get("flows", [])
            if isinstance(item, dict) and item.get("flow_id")
        }
        flow_states: list[dict[str, object]] = []
        for row in rows:
            baseline_flow = flow_baselines.get(row["flow_id"])
            if not baseline_flow:
                raise MeasurementError(f"baseline manifest 缺少 flow: {row['flow_id']}")
            node_routes = self.capture_node_route_devs(trace_targets, row["dst_ip"])
            current_node_route_devs = {item["node"]: str(item["route_dev"]) for item in node_routes}
            expected_node_route_devs = {
                item["node"]: str(item["route_dev"])
                for item in baseline_flow.get("node_route_devs", [])
                if isinstance(item, dict) and item.get("node")
            }
            node_route_checks = []
            for node in trace_targets:
                current_dev = current_node_route_devs.get(node, "")
                expected_dev = expected_node_route_devs.get(node, "")
                node_route_checks.append(
                    {
                        "node": node,
                        "expected_route_dev": expected_dev,
                        "current_route_dev": current_dev,
                        "matches": current_dev == expected_dev,
                    }
                )
            current_path: list[str] = []
            current_path_error = ""
            try:
                current_path = self.reconstruct_route_path(
                    row["src_name"],
                    row["dst_name"],
                    current_node_route_devs,
                    trace_targets,
                )
            except MeasurementError as exc:
                current_path_error = str(exc)
            expected_path = list(baseline_flow.get("baseline_path", []))
            src_raw, src_route_dev = self.route_get(row["src_pid"], row["dst_ip"], row["src_ip"])
            matches_old_if = src_route_dev == baseline_flow.get("initial_old_if", "")
            all_nodes_match = all(item["matches"] for item in node_route_checks)
            matches_path = bool(current_path) and current_path == expected_path
            if self.baseline_check_mode == "old_if":
                ready = all_nodes_match
            else:
                ready = matches_path
            flow_states.append(
                {
                    "flow_id": row["flow_id"],
                    "src_node": row["src_name"],
                    "dst_node": row["dst_name"],
                    "expected_old_if": baseline_flow.get("initial_old_if", ""),
                    "current_old_if": src_route_dev,
                    "matches_old_if": matches_old_if,
                    "source_route_raw": src_raw,
                    "all_nodes_match": all_nodes_match,
                    "expected_path": expected_path,
                    "current_path": current_path,
                    "current_path_error": current_path_error,
                    "matches_path": matches_path,
                    "node_route_checks": node_route_checks,
                    "ready": ready,
                }
            )
        return {
            "captured_at_ns": time.monotonic_ns(),
            "baseline_check_mode": self.baseline_check_mode,
            "trace_target_nodes": trace_targets,
            "flows": flow_states,
            "ready": all(item["ready"] for item in flow_states),
        }

    def wait_for_baseline(self, rows: list[dict[str, str]], baseline_manifest: dict[str, object]) -> dict[str, object]:
        deadline = time.monotonic() + self.baseline_ready_timeout_sec
        last_state: dict[str, object] | None = None
        while True:
            last_state = self.evaluate_baseline_state(rows, baseline_manifest)
            if last_state.get("ready"):
                return last_state
            if time.monotonic() >= deadline:
                raise MeasurementError(
                    f"基线未恢复: mode={self.baseline_check_mode}; 详情见 prefault_baseline_status.json"
                )
            time.sleep(self.baseline_poll_sec)

    def write_prefault_baseline_status(self, state: dict[str, object]) -> None:
        (self.out_dir / "prefault_baseline_status.json").write_text(
            json.dumps(state, indent=2),
            encoding="utf-8",
        )

    def route_get_snapshot(self, row: dict[str, str]) -> dict[str, object]:
        raw, route_dev = self.route_get(row["src_pid"], row["dst_ip"], row["src_ip"])
        return {
            "flow_id": row["flow_id"],
            "src_node": row["src_name"],
            "dst_node": row["dst_name"],
            "src_ip": row["src_ip"],
            "dst_ip": row["dst_ip"],
            "expected_old_if": row["old_if"],
            "route_dev": route_dev,
            "matches_old_if": route_dev == row["old_if"],
            "raw": raw,
        }

    def write_prefault_route_snapshot(self, rows: list[dict[str, str]]) -> None:
        payload = {
            "captured_at_ns": time.monotonic_ns(),
            "flows": [],
        }
        for row in rows:
            if row["flow_id"] not in self.prefault_route_snapshot_ids:
                continue
            payload["flows"].append(self.route_get_snapshot(row))
        (self.out_dir / "prefault_route_snapshot.json").write_text(
            json.dumps(payload, indent=2),
            encoding="utf-8",
        )

    def stop_processes(self) -> None:
        while self.running:
            proc = self.running.pop()
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()

    def _spawn(self, args: list[str], log_path: Path) -> subprocess.Popen[str]:
        fh = log_path.open("w", encoding="utf-8")
        proc = subprocess.Popen(args, stdout=fh, stderr=subprocess.STDOUT, text=True)
        self.running.append(proc)
        return proc

    def dump_pinned_map(self, map_name: str, out_name: str) -> None:
        payload = self.run_command(
            [
                "bpftool",
                "-j",
                "map",
                "dump",
                "pinned",
                f"{self.trace_pin_path}/{map_name}",
            ]
        )
        (self.out_dir / out_name).write_text(payload, encoding="utf-8")

    @staticmethod
    def _fmt_ms(value: object) -> str:
        if value is None or value == "":
            return "NA"
        return f"{float(value):.6f}"

    def inspect_receiver_recovery(self, row: dict[str, str]) -> dict[str, object]:
        payload = self.run_command(
            [
                "python3",
                str(RECEIVER_RECOVERY_INSPECT),
                "--run-dir",
                str(self.out_dir),
                "--flow-id",
                row["flow_id"],
                "--stable-n",
                str(self.receiver_stable_n),
                "--min-gap-ms",
                str(self.receiver_min_gap_ms),
                "--gap-factor",
                str(self.receiver_gap_factor),
            ]
        )
        result = json.loads(payload)
        flow_dir = Path(row["flow_dir"])
        (flow_dir / "receiver_recovery_summary.json").write_text(
            json.dumps(result, indent=2),
            encoding="utf-8",
        )
        return result

    def write_receiver_recovery_summary(self, rows: list[dict[str, str]]) -> None:
        summary_rows: list[dict[str, object]] = []
        text_lines: list[str] = []
        for row in rows:
            result = self.inspect_receiver_recovery(row)
            metrics = result.get("metrics_ms", {})
            summary_rows.append(
                {
                    "flow_id": row["flow_id"],
                    "category": row["category"],
                    "src_node": row["src_name"],
                    "dst_node": row["dst_name"],
                    **result,
                }
            )
            text_lines.append(row["flow_id"])
            text_lines.append(
                f"- run_001 : blackhole {self._fmt_ms(metrics.get('blackhole_first_ms', metrics.get('old_last_to_recovered_first_ms')))} / "
                f"stable {self._fmt_ms(metrics.get('blackhole_stable_ms', metrics.get('old_last_to_recovered_stable_ms')))} ms"
            )
        payload = {
            "rows": summary_rows,
            "stable_n": self.receiver_stable_n,
            "min_gap_ms": self.receiver_min_gap_ms,
            "gap_factor": self.receiver_gap_factor,
        }
        (self.out_dir / "receiver_recovery_summary.json").write_text(
            json.dumps(payload, indent=2),
            encoding="utf-8",
        )
        (self.out_dir / "receiver_recovery_summary.txt").write_text(
            "\n".join(text_lines) + ("\n" if text_lines else ""),
            encoding="utf-8",
        )

    def run(self) -> int:
        self.out_dir.mkdir(parents=True, exist_ok=True)
        base_rows = self.helper.generate_flow_rows()
        trace_targets = self.trace_target_nodes(base_rows)
        baseline_manifest = self.ensure_baseline_manifest(base_rows, trace_targets)
        self.run_command(["bash", "-lc", self.helper.restore_cmd()])
        rows = self.prepare_rows(base_rows, baseline_manifest)
        baseline_state = self.wait_for_baseline(rows, baseline_manifest)
        self.write_flowset(rows)
        self.write_trace_targets(trace_targets)
        self.write_prefault_baseline_status(baseline_state)
        self.configure_trace(rows)
        self.attach_trace_filters()

        receivers: list[tuple[subprocess.Popen[str], Path]] = []
        senders: list[tuple[subprocess.Popen[str], Path]] = []
        for row in rows:
            flow_dir = Path(row["flow_dir"])
            recv_args = [
                "nsenter",
                "-t",
                row["dst_pid"],
                "-n",
                "python3",
                str(UDP_CANARY),
                "recv",
                "--bind-ip",
                row["dst_ip"],
                "--dest-port",
                row["dst_port"],
                "--log-file",
                str(flow_dir / "receiver.csv"),
                "--magic",
                hex(self.magic),
            ]
            send_args = [
                "nsenter",
                "-t",
                row["src_pid"],
                "-n",
                "python3",
                str(UDP_CANARY),
                "send",
                "--bind-ip",
                row["src_ip"],
                "--dest-ip",
                row["dst_ip"],
                "--src-port",
                row["src_port"],
                "--dest-port",
                row["dst_port"],
                "--pps",
                str(self.pps),
                "--duration-sec",
                str(self.send_sec),
                "--payload-len",
                str(self.payload_len),
                "--magic",
                hex(self.magic),
            ]
            receivers.append((self._spawn(recv_args, flow_dir / "receiver.log"), flow_dir))
            senders.append((self._spawn(send_args, flow_dir / "sender.log"), flow_dir))

        time.sleep(self.prefault_sec)
        prefault_baseline_state = self.evaluate_baseline_state(rows, baseline_manifest)
        self.write_prefault_baseline_status(prefault_baseline_state)
        if not prefault_baseline_state.get("ready"):
            raise MeasurementError("触发前基线漂移，未保持在初始基线；实验已中止")
        self.write_prefault_route_snapshot(rows)
        trigger_start_ns = time.monotonic_ns()
        self.configure_recovery(rows, trigger_start_ns)
        (self.out_dir / "trigger_times.json").write_text(
            json.dumps({"trigger_start_ns": trigger_start_ns}), encoding="utf-8"
        )
        self.run_command(["bash", "-lc", self.helper.trigger_cmd()])
        (self.out_dir / "trigger_end.json").write_text(
            json.dumps({"trigger_end_ns": time.monotonic_ns()}), encoding="utf-8"
        )

        for proc, _ in senders:
            proc.wait()
            if proc in self.running:
                self.running.remove(proc)
        time.sleep(self.post_sec)
        for proc, _ in receivers:
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=5)
            if proc in self.running:
                self.running.remove(proc)

        self.dump_pinned_map("canary_trace_map", "canary_trace_map.json")
        self.dump_pinned_map("canary_trace_ip_debug_map", "canary_trace_ip_debug_map.json")
        self.dump_pinned_map("canary_trace_flow_debug_map", "canary_trace_flow_debug_map.json")
        self.dump_pinned_map("canary_trace_if_debug_map", "canary_trace_if_debug_map.json")
        self.dump_pinned_map("canary_trace_recovery_summary_map", "canary_trace_recovery_summary_map.json")
        self.write_receiver_recovery_summary(rows)
        self.run_command(["python3", str(TRACE_INSPECT), "--outdir", str(self.out_dir)])
        self.run_command(["python3", str(RECOVERY_FORMAT), "--outdir", str(self.out_dir), "--run-label", "run_001"])
        self.run_command(["bash", "-lc", self.helper.restore_cmd()])
        return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Concurrent kernel path trace runner.")
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--meta-env", required=True)
    parser.add_argument("--flowset-mode", default=env_text("FLOWSET_MODE", "fault_adjacent"))
    return parser


def main() -> int:
    if os.geteuid() != 0:
        raise SystemExit("请使用 root 运行。")
    for command in ("docker", "nsenter", "bash", "python3", "bpftool"):
        if shutil.which(command) is None:
            raise SystemExit(f"缺少 {command}")
    args = build_parser().parse_args()
    tracer = KernelPathTrace(
        meta_env=Path(args.meta_env).resolve(),
        flowset_mode=args.flowset_mode,
        out_dir=Path(args.out_dir).resolve(),
    )

    def _cleanup(_sig, _frame):
        tracer.stop_processes()
        raise SystemExit(130)

    signal.signal(signal.SIGINT, _cleanup)
    signal.signal(signal.SIGTERM, _cleanup)
    return tracer.run()


if __name__ == "__main__":
    raise SystemExit(main())
