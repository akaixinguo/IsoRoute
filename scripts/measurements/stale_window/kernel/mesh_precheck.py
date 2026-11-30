#!/usr/bin/env python3

from __future__ import annotations

import argparse
import csv
import subprocess
from pathlib import Path

import sys


SCRIPT_DIR = Path(__file__).resolve().parent
SHARE_DIR = SCRIPT_DIR.parent / "share"
sys.path.insert(0, str(SHARE_DIR))

from mesh_topology import MeshTopology, parse_meta_env, wrap_next, wrap_prev


def run(args: list[str], check: bool = True) -> str:
    result = subprocess.run(args, text=True, capture_output=True, check=False)
    if check and result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        raise RuntimeError(f"command failed: {' '.join(args)}; {detail}")
    return result.stdout


def docker_pid(node: str) -> str:
    return run(["docker", "inspect", "-f", "{{.State.Pid}}", node]).strip()


def route_dev_for(pid: str, src_ip: str, dst_ip: str) -> str:
    out = run(["nsenter", "-t", pid, "-n", "ip", "route", "get", dst_ip, "from", src_ip], check=False).strip()
    tokens = out.split()
    for idx, token in enumerate(tokens[:-1]):
        if token == "dev":
            return tokens[idx + 1]
    return "none"


def mesh_node_idx(mesh: MeshTopology, plane: int, sat: int) -> int:
    return (plane - 1) * mesh.mesh_sats + sat


def mesh_plane_sat(mesh: MeshTopology, idx: int) -> tuple[int, int]:
    plane = (idx - 1) // mesh.mesh_sats + 1
    sat = (idx - 1) % mesh.mesh_sats + 1
    return plane, sat


def node_name(mesh: MeshTopology, idx: int) -> str:
    plane, sat = mesh_plane_sat(mesh, idx)
    return f"{mesh.container_prefix}S{plane}_{sat}"


def loop_ip(mesh: MeshTopology, idx: int) -> str:
    plane, sat = mesh_plane_sat(mesh, idx)
    return f"10.{plane}.{sat}.1"


def generate_rows(mesh: MeshTopology, mode: str) -> list[dict[str, str]]:
    center_plane = mesh.center_plane
    center_sat = mesh.center_sat
    next_plane = mesh.next_plane
    prev_plane = wrap_prev(center_plane, mesh.mesh_planes)
    prev_sat = mesh.prev_sat
    next_sat = mesh.next_sat

    specs = [
        ("fault_edge_lr", mesh_node_idx(mesh, center_plane, center_sat), mesh_node_idx(mesh, next_plane, center_sat)),
        ("fault_edge_rl", mesh_node_idx(mesh, next_plane, center_sat), mesh_node_idx(mesh, center_plane, center_sat)),
        ("fault_ring_a_lr", mesh_node_idx(mesh, center_plane, prev_sat), mesh_node_idx(mesh, center_plane, next_sat)),
        ("fault_ring_a_rl", mesh_node_idx(mesh, center_plane, next_sat), mesh_node_idx(mesh, center_plane, prev_sat)),
        ("fault_ring_b_lr", mesh_node_idx(mesh, next_plane, prev_sat), mesh_node_idx(mesh, next_plane, next_sat)),
        ("fault_ring_b_rl", mesh_node_idx(mesh, next_plane, next_sat), mesh_node_idx(mesh, next_plane, prev_sat)),
        ("fault_span_ud", mesh_node_idx(mesh, prev_plane, center_sat), mesh_node_idx(mesh, next_plane, center_sat)),
        ("fault_span_du", mesh_node_idx(mesh, next_plane, center_sat), mesh_node_idx(mesh, prev_plane, center_sat)),
    ]
    rows = [
        {
            "flow_id": flow_id,
            "src_node": node_name(mesh, src_idx),
            "dst_node": node_name(mesh, dst_idx),
            "src_ip": loop_ip(mesh, src_idx),
            "dst_ip": loop_ip(mesh, dst_idx),
        }
        for flow_id, src_idx, dst_idx in specs
    ]
    if mode == "all" or mode == "fault_adjacent":
        return rows
    if mode == "fault_edge_only":
        return [row for row in rows if row["flow_id"] in {"fault_edge_lr", "fault_edge_rl"}]
    raise RuntimeError(f"unsupported flowset mode: {mode}")


def main() -> int:
    parser = argparse.ArgumentParser(description="One-shot mesh precheck for kernel stale-window.")
    parser.add_argument("--meta-env", required=True)
    parser.add_argument("--out-csv", required=True)
    parser.add_argument("--flowset-mode", default="fault_edge_only")
    args = parser.parse_args()

    meta_env = Path(args.meta_env).resolve()
    meta = parse_meta_env(meta_env)
    if meta.get("topology_mode") != "mesh":
        raise SystemExit("meta.env is not mesh topology")
    mesh = MeshTopology.from_meta(meta_env)
    rows = generate_rows(mesh, args.flowset_mode)

    out_rows: list[list[str]] = []
    failed = False
    for row in rows:
        pid = docker_pid(row["src_node"])
        route_dev = route_dev_for(pid, row["src_ip"], row["dst_ip"])
        result = subprocess.run(
            [
                "nsenter",
                "-t",
                pid,
                "-n",
                "ping",
                "-I",
                row["src_ip"],
                "-c",
                "1",
                "-W",
                "1",
                row["dst_ip"],
            ],
            text=True,
            capture_output=True,
            check=False,
        )
        ping_ok = "1" if result.returncode == 0 else "0"
        if ping_ok == "0" or route_dev == "none":
            failed = True
        out_rows.append(
            [
                row["flow_id"],
                row["src_node"],
                row["dst_node"],
                row["src_ip"],
                row["dst_ip"],
                route_dev,
                ping_ok,
            ]
        )
        print(f"{row['flow_id']} route_dev={route_dev} ping_ok={ping_ok}")

    out_csv = Path(args.out_csv).resolve()
    out_csv.parent.mkdir(parents=True, exist_ok=True)
    with out_csv.open("w", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh)
        writer.writerow(["flow_id", "src_node", "dst_node", "src_ip", "dst_ip", "route_dev", "ping_ok"])
        writer.writerows(out_rows)

    print(f"precheck_csv={out_csv}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
