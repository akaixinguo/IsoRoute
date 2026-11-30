#!/usr/bin/env python3
import argparse
import csv
import json
import statistics
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class PathSpec:
    family: str
    src_container: str
    src_ip: str
    dst_container: str
    dst_ip: str


def run(cmd: list[str], timeout: float | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=timeout,
        check=False,
    )


def load_env_kv(path: Path) -> dict[str, str]:
    kv: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line or "=" not in line:
            continue
        k, v = line.split("=", 1)
        kv[k.strip()] = v.strip()
    return kv


def run_iperf_once(
    path: PathSpec,
    protocol: str,
    packet_size: int,
    duration_sec: int,
    udp_bandwidth: str,
) -> dict[str, float | int | str]:
    run(
        [
            "docker",
            "exec",
            path.dst_container,
            "sh",
            "-lc",
            "pkill -f '/usr/bin/iperf3 -s' >/dev/null 2>&1 || true",
        ],
        timeout=10,
    )
    server_cmd = [
        "docker",
        "exec",
        path.dst_container,
        "sh",
        "-lc",
        f"/usr/bin/iperf3 -s -1 -B {path.dst_ip}",
    ]
    server = subprocess.Popen(
        server_cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    time.sleep(1.0)

    client_inner = f"/usr/bin/iperf3 -c {path.dst_ip} -B {path.src_ip} -t {duration_sec} -l {packet_size} -J --connect-timeout 3000"
    if protocol == "udp":
        client_inner += f" -u -b {udp_bandwidth}"

    client = run(
        ["docker", "exec", path.src_container, "sh", "-lc", client_inner],
        timeout=duration_sec + 30,
    )

    try:
        _, server_stderr = server.communicate(timeout=duration_sec + 30)
    except subprocess.TimeoutExpired:
        server.kill()
        _, server_stderr = server.communicate()

    if client.returncode != 0:
        raise RuntimeError(
            f"iperf3 client failed: rc={client.returncode}, stderr={client.stderr.strip()}, stdout={client.stdout[:400]}"
        )

    try:
        data = json.loads(client.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"failed to parse client JSON: {exc}") from exc

    result: dict[str, float | int | str] = {
        "family": path.family,
        "protocol": protocol,
        "packet_size_bytes": packet_size,
        "duration_sec": duration_sec,
        "udp_target_bitrate": udp_bandwidth if protocol == "udp" else "",
        "server_rc": server.returncode,
        "server_stderr": server_stderr.strip(),
    }

    if protocol == "tcp":
        end = data["end"]
        result.update(
            {
                "sender_bps": float(end["sum_sent"]["bits_per_second"]),
                "receiver_bps": float(end["sum_received"]["bits_per_second"]),
                "retransmits": int(end["sum_sent"].get("retransmits", 0)),
                "mean_rtt_us": float(end["streams"][0]["sender"].get("mean_rtt", 0.0)),
                "lost_percent": 0.0,
                "jitter_ms": 0.0,
            }
        )
    else:
        end = data["end"]
        udp = end["sum"]
        result.update(
            {
                "sender_bps": float(udp["bits_per_second"]),
                "receiver_bps": float(udp["bits_per_second"]),
                "retransmits": 0,
                "mean_rtt_us": 0.0,
                "lost_percent": float(udp.get("lost_percent", 0.0)),
                "jitter_ms": float(udp.get("jitter_ms", 0.0)),
            }
        )

    return result


def mean(values: list[float]) -> float:
    return sum(values) / len(values) if values else 0.0


def pstdev(values: list[float]) -> float:
    return statistics.pstdev(values) if len(values) > 1 else 0.0


def write_csv(path: Path, rows: list[dict[str, object]], fieldnames: list[str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        writer = csv.DictWriter(fh, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(rows)


def summarize(rows: list[dict[str, object]]) -> list[dict[str, object]]:
    grouped: dict[tuple[str, str, int], list[dict[str, object]]] = {}
    for row in rows:
        key = (str(row["family"]), str(row["protocol"]), int(row["packet_size_bytes"]))
        grouped.setdefault(key, []).append(row)

    summary_rows: list[dict[str, object]] = []
    for (family, protocol, packet_size), group in sorted(grouped.items()):
        receiver_bps_values = [float(row["receiver_bps"]) for row in group]
        lost_values = [float(row["lost_percent"]) for row in group]
        jitter_values = [float(row["jitter_ms"]) for row in group]
        retrans_values = [int(row["retransmits"]) for row in group]
        mean_rtt_values = [float(row["mean_rtt_us"]) for row in group]
        summary_rows.append(
            {
                "family": family,
                "protocol": protocol,
                "packet_size_bytes": packet_size,
                "repeats": len(group),
                "receiver_bps_mean": mean(receiver_bps_values),
                "receiver_bps_std": pstdev(receiver_bps_values),
                "receiver_mbps_mean": mean(receiver_bps_values) / 1e6,
                "receiver_mbps_std": pstdev(receiver_bps_values) / 1e6,
                "lost_percent_mean": mean(lost_values),
                "lost_percent_std": pstdev(lost_values),
                "jitter_ms_mean": mean(jitter_values),
                "jitter_ms_std": pstdev(jitter_values),
                "retransmits_mean": mean([float(x) for x in retrans_values]),
                "mean_rtt_us_mean": mean(mean_rtt_values),
            }
        )
    return summary_rows


def main() -> None:
    parser = argparse.ArgumentParser(description="Run FIBypass iperf3 packet-size sweep on selected mesh paths.")
    parser.add_argument("--info-env", default="/tmp/fibypass_mesh_72x22_latest.env")
    parser.add_argument("--instance-name", default="")
    parser.add_argument(
        "--packet-sizes",
        default="64,128,256,512,1024,1400",
        help="Comma-separated iperf3 block sizes in bytes",
    )
    parser.add_argument(
        "--protocols",
        default="tcp,udp",
        help="Comma-separated protocols: tcp,udp",
    )
    parser.add_argument("--repeats", type=int, default=10)
    parser.add_argument("--duration-sec", type=int, default=5)
    parser.add_argument("--udp-bandwidth", default="100M")
    parser.add_argument("--output-dir", required=True)
    args = parser.parse_args()

    instance_name = args.instance_name.strip()
    if not instance_name:
        env = load_env_kv(Path(args.info_env))
        instance_name = env.get("INSTANCE_NAME", "").strip()
    if not instance_name:
        raise RuntimeError("failed to infer INSTANCE_NAME; provide --instance-name or a valid --info-env")

    packet_sizes = [int(item.strip()) for item in args.packet_sizes.split(",") if item.strip()]
    protocols = [item.strip() for item in args.protocols.split(",") if item.strip()]
    output_dir = Path(args.output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)

    paths = [
        PathSpec(
            family="row",
            src_container=f"{instance_name}-S1_1",
            src_ip="10.1.1.1",
            dst_container=f"{instance_name}-S1_11",
            dst_ip="10.1.11.1",
        ),
        PathSpec(
            family="plane",
            src_container=f"{instance_name}-S1_1",
            src_ip="10.1.1.1",
            dst_container=f"{instance_name}-S11_1",
            dst_ip="10.11.1.1",
        ),
    ]

    run_rows: list[dict[str, object]] = []
    total_runs = len(paths) * len(packet_sizes) * len(protocols) * args.repeats
    current = 0

    for path in paths:
        for protocol in protocols:
            for packet_size in packet_sizes:
                for repeat_idx in range(1, args.repeats + 1):
                    current += 1
                    print(
                        f"[{current}/{total_runs}] family={path.family} protocol={protocol} size={packet_size} repeat={repeat_idx}",
                        flush=True,
                    )
                    row = run_iperf_once(
                        path=path,
                        protocol=protocol,
                        packet_size=packet_size,
                        duration_sec=args.duration_sec,
                        udp_bandwidth=args.udp_bandwidth,
                    )
                    row["repeat"] = repeat_idx
                    run_rows.append(row)

    raw_fields = [
        "family",
        "protocol",
        "packet_size_bytes",
        "repeat",
        "duration_sec",
        "udp_target_bitrate",
        "sender_bps",
        "receiver_bps",
        "retransmits",
        "mean_rtt_us",
        "lost_percent",
        "jitter_ms",
        "server_rc",
        "server_stderr",
    ]
    write_csv(output_dir / "fibypass_iperf_packet_sweep_runs.csv", run_rows, raw_fields)

    summary_rows = summarize(run_rows)
    summary_fields = [
        "family",
        "protocol",
        "packet_size_bytes",
        "repeats",
        "receiver_bps_mean",
        "receiver_bps_std",
        "receiver_mbps_mean",
        "receiver_mbps_std",
        "lost_percent_mean",
        "lost_percent_std",
        "jitter_ms_mean",
        "jitter_ms_std",
        "retransmits_mean",
        "mean_rtt_us_mean",
    ]
    write_csv(output_dir / "fibypass_iperf_packet_sweep_summary.csv", summary_rows, summary_fields)


if __name__ == "__main__":
    main()
