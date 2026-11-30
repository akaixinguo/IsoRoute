#!/usr/bin/env python3
import argparse
import csv
from pathlib import Path


def load_rows(path: Path) -> list[dict[str, str]]:
    with path.open("r", encoding="utf-8", newline="") as fh:
        return list(csv.DictReader(fh))


def index(rows: list[dict[str, str]]) -> dict[tuple[str, str, str], dict[str, str]]:
    return {(r["family"], r["protocol"], r["packet_size_bytes"]): r for r in rows}


def write_rows(path: Path, fieldnames: list[str], rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=fieldnames)
        w.writeheader()
        w.writerows(rows)


def main() -> None:
    p = argparse.ArgumentParser(description="Merge iperf3 summary CSVs with selective override.")
    p.add_argument("--base-summary-csv", required=True)
    p.add_argument("--override-summary-csv", required=True)
    p.add_argument("--output-summary-csv", required=True)
    p.add_argument(
        "--override-protocol",
        default="tcp",
        help="Only override rows matching this protocol",
    )
    p.add_argument(
        "--override-packet-sizes",
        default="64,128",
        help="Comma-separated packet sizes to override",
    )
    args = p.parse_args()

    base_rows = load_rows(Path(args.base_summary_csv))
    override_rows = load_rows(Path(args.override_summary_csv))
    override_map = index(override_rows)
    override_sizes = {s.strip() for s in args.override_packet_sizes.split(",") if s.strip()}

    merged: list[dict[str, str]] = []
    for row in base_rows:
        if row["protocol"] == args.override_protocol and row["packet_size_bytes"] in override_sizes:
            key = (row["family"], row["protocol"], row["packet_size_bytes"])
            if key in override_map:
                merged.append(override_map[key])
                continue
        merged.append(row)

    write_rows(Path(args.output_summary_csv), list(base_rows[0].keys()), merged)


if __name__ == "__main__":
    main()
