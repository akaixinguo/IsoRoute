#!/usr/bin/env python3

from __future__ import annotations

import argparse
import os
from dataclasses import asdict, dataclass
from pathlib import Path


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


def wrap_prev(value: int, upper: int) -> int:
    return upper if value <= 1 else value - 1


def wrap_next(value: int, upper: int) -> int:
    return 1 if value >= upper else value + 1


@dataclass
class MeshTopology:
    topology_mode: str
    instance_name: str
    container_prefix: str
    target_label: str
    mesh_planes: int
    mesh_sats: int
    center_plane: int
    center_sat: int
    prev_sat: int
    next_sat: int
    next_plane: int
    fault_node_a: str
    fault_node_b: str
    fault_dev_a: str
    fault_dev_b: str
    source_node: str
    source_container: str
    source_ip: str
    target_node: str
    target_container: str
    target_ip: str
    canary_prefix: str
    old_if: str
    new_if: str
    rib_check_if: str

    @staticmethod
    def node_id(plane: int, sat: int) -> str:
        return f"S{plane}_{sat}"

    @staticmethod
    def loop_ip(plane: int, sat: int) -> str:
        return f"10.{plane}.{sat}.1"

    @staticmethod
    def iface(node_a: str, node_b: str) -> str:
        return f"v{node_a}_{node_b}"

    @classmethod
    def from_dimensions(
        cls,
        *,
        mesh_planes: int,
        mesh_sats: int,
        container_prefix: str,
        instance_name: str,
    ) -> "MeshTopology":
        if mesh_planes < 2:
            raise ValueError("mesh_planes must be >= 2")
        if mesh_sats < 2:
            raise ValueError("mesh_sats must be >= 2")

        center_plane = (mesh_planes + 1) // 2
        center_sat = (mesh_sats + 1) // 2
        next_plane = wrap_next(center_plane, mesh_planes)
        prev_sat = wrap_prev(center_sat, mesh_sats)
        next_sat = wrap_next(center_sat, mesh_sats)

        node_a = cls.node_id(center_plane, center_sat)
        node_b = cls.node_id(next_plane, center_sat)
        node_prev = cls.node_id(center_plane, prev_sat)

        return cls(
            topology_mode="mesh",
            instance_name=instance_name,
            container_prefix=container_prefix,
            target_label=f"fpm={instance_name}",
            mesh_planes=mesh_planes,
            mesh_sats=mesh_sats,
            center_plane=center_plane,
            center_sat=center_sat,
            prev_sat=prev_sat,
            next_sat=next_sat,
            next_plane=next_plane,
            fault_node_a=f"{container_prefix}{node_a}",
            fault_node_b=f"{container_prefix}{node_b}",
            fault_dev_a=cls.iface(node_a, node_b),
            fault_dev_b=cls.iface(node_b, node_a),
            source_node=node_a,
            source_container=f"{container_prefix}{node_a}",
            source_ip=cls.loop_ip(center_plane, center_sat),
            target_node=node_b,
            target_container=f"{container_prefix}{node_b}",
            target_ip=cls.loop_ip(next_plane, center_sat),
            canary_prefix=f"{cls.loop_ip(next_plane, center_sat)}/32",
            old_if=cls.iface(node_a, node_b),
            new_if=cls.iface(node_a, node_prev),
            rib_check_if=cls.iface(node_a, node_b),
        )

    @classmethod
    def from_meta(cls, path: Path) -> "MeshTopology":
        meta = parse_meta_env(path)
        topology_mode = meta.get("topology_mode", "")
        if topology_mode != "mesh":
            raise ValueError(f"unsupported topology_mode={topology_mode!r}")
        return cls.from_dimensions(
            mesh_planes=int(meta["mesh_planes"]),
            mesh_sats=int(meta["mesh_sats"]),
            container_prefix=meta.get("container_prefix", ""),
            instance_name=meta.get("instance_name", "mesh"),
        )

    def to_env(self) -> dict[str, str]:
        return {key: str(value) for key, value in asdict(self).items()}


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Describe the shared mesh(Grid+) stale-window topology.")
    sub = parser.add_subparsers(dest="command", required=True)

    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--mesh-planes", type=int)
    common.add_argument("--mesh-sats", type=int)
    common.add_argument("--container-prefix", default="")
    common.add_argument("--instance-name", default="mesh")
    common.add_argument("--meta-env")

    export = sub.add_parser("export-env", parents=[common])
    export.add_argument("--shell", action="store_true")

    return parser


def load_topology(args: argparse.Namespace) -> MeshTopology:
    if args.meta_env:
        return MeshTopology.from_meta(Path(args.meta_env).resolve())

    mesh_planes = args.mesh_planes or int(os.environ.get("MESH_PLANES", "5"))
    mesh_sats = args.mesh_sats or int(os.environ.get("MESH_SATS", "5"))
    container_prefix = args.container_prefix or os.environ.get("CONTAINER_PREFIX", "")
    instance_name = args.instance_name or os.environ.get("INSTANCE_NAME", "mesh")
    return MeshTopology.from_dimensions(
        mesh_planes=mesh_planes,
        mesh_sats=mesh_sats,
        container_prefix=container_prefix,
        instance_name=instance_name,
    )


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    topology = load_topology(args)
    for key, value in topology.to_env().items():
        if args.shell:
            print(f"export {key}={value}")
        else:
            print(f"{key}={value}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
