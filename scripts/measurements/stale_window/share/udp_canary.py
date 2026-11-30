#!/usr/bin/env python3

import argparse
import signal
import socket
import struct
import sys
import time


DEFAULT_MAGIC = 0x43414E52  # "CANR"
RUNNING = True


def _stop(_sig, _frame):
    global RUNNING
    RUNNING = False


def run_sender(args: argparse.Namespace) -> int:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.bind_ip, args.src_port))

    interval_ns = 0
    if args.pps > 0:
        interval_ns = int(1_000_000_000 / args.pps)
    duration_ns = int(args.duration_sec * 1_000_000_000)
    start_ns = time.monotonic_ns()
    next_send_ns = start_ns
    seq = args.start_seq

    while RUNNING:
        now_ns = time.monotonic_ns()
        if duration_ns > 0 and now_ns - start_ns >= duration_ns:
            break
        if interval_ns > 0 and now_ns < next_send_ns:
            time.sleep(min((next_send_ns - now_ns) / 1_000_000_000, 0.001))
            continue

        # Advance the probe sequence on every scheduled send attempt,
        # even when the local stack has no usable route. Otherwise
        # unreachable periods disappear from the receiver-side sequence
        # trace and the loss metric becomes sender-dependent.
        attempt_ns = time.monotonic_ns()
        payload = struct.pack("!IIQ", args.magic, seq, attempt_ns)
        if len(payload) < args.payload_len:
            payload += b"\x00" * (args.payload_len - len(payload))
        try:
            sock.sendto(payload, (args.dest_ip, args.dest_port))
        except OSError:
            # A transient unreachable route is the condition we are measuring.
            # Keep the logical send clock moving so the next successful packet
            # exposes the dropped-attempt gap in its sequence number.
            pass
        seq += 1
        if interval_ns > 0:
            next_send_ns += interval_ns

    return 0


def run_receiver(args: argparse.Namespace) -> int:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.bind_ip, args.dest_port))
    sock.settimeout(1.0)

    out = None
    if args.log_file:
        out = open(args.log_file, "w", encoding="utf-8")
        out.write("recv_monotonic_ns,send_monotonic_ns,seq,src_ip,src_port,size\n")

    while RUNNING:
        try:
            data, addr = sock.recvfrom(2048)
        except socket.timeout:
            continue
        except OSError:
            break

        now_ns = time.monotonic_ns()
        seq = -1
        send_ns = 0
        if len(data) >= 8:
            magic, seq = struct.unpack("!II", data[:8])
            if magic != args.magic:
                continue
            if len(data) >= 16:
                send_ns = struct.unpack("!Q", data[8:16])[0]
        if out is not None:
            out.write(f"{now_ns},{send_ns},{seq},{addr[0]},{addr[1]},{len(data)}\n")
            out.flush()

    if out is not None:
        out.close()
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Send or receive lightweight UDP canary packets.")
    sub = parser.add_subparsers(dest="mode", required=True)

    send = sub.add_parser("send")
    send.add_argument("--bind-ip", default="0.0.0.0")
    send.add_argument("--dest-ip", required=True)
    send.add_argument("--src-port", type=int, required=True)
    send.add_argument("--dest-port", type=int, required=True)
    send.add_argument("--pps", type=int, default=1000)
    send.add_argument("--duration-sec", type=float, default=10.0)
    send.add_argument("--payload-len", type=int, default=64)
    send.add_argument("--start-seq", type=int, default=1)
    send.add_argument("--magic", type=lambda x: int(x, 0), default=DEFAULT_MAGIC)

    recv = sub.add_parser("recv")
    recv.add_argument("--bind-ip", default="0.0.0.0")
    recv.add_argument("--dest-port", type=int, required=True)
    recv.add_argument("--log-file")
    recv.add_argument("--magic", type=lambda x: int(x, 0), default=DEFAULT_MAGIC)

    return parser


def main() -> int:
    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    parser = build_parser()
    args = parser.parse_args()
    if args.mode == "send":
        return run_sender(args)
    if args.mode == "recv":
        return run_receiver(args)
    parser.print_help(sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
