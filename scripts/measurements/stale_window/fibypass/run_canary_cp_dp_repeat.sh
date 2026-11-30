#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 11 ]]; then
  echo "usage: $0 OUTDIR RUNS SRC_PID DST_PID SRC_IP DST_IP SRC_PORT DST_PORT OLD_IF NEW_IF CANARY_PREFIX" >&2
  exit 1
fi

OUTDIR="$1"
RUNS="$2"
SRC_PID="$3"
DST_PID="$4"
SRC_IP="$5"
DST_IP="$6"
SRC_PORT="$7"
DST_PORT="$8"
OLD_IF="$9"
NEW_IF="${10}"
CANARY_PREFIX="${11}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SINGLE_RUN_SCRIPT="$SCRIPT_DIR/run_canary_cp_dp_test.sh"
RESET_BASELINE_CMD="${RESET_BASELINE_CMD:-}"
BASELINE_SETTLE_SEC="${BASELINE_SETTLE_SEC:-1}"

if [[ "${EUID}" -ne 0 ]]; then
  echo "must run as root" >&2
  exit 1
fi

if [[ -z "$RESET_BASELINE_CMD" ]]; then
  echo "RESET_BASELINE_CMD is required" >&2
  exit 1
fi

if ! [[ "$RUNS" =~ ^[0-9]+$ ]] || (( RUNS <= 0 )); then
  echo "RUNS must be a positive integer" >&2
  exit 1
fi

mkdir -p "$OUTDIR"

STATUS_CSV="$OUTDIR/repeat_status.csv"
SUMMARY_CSV="$OUTDIR/repeat_summary.csv"

echo "run,status,run_dir" >"$STATUS_CSV"
echo "run,status,metric_source,prefault_route_ok,prefault_packet_ok,receive_count,handle_count,receiver_packets,receiver_observed_gap,receiver_gap_threshold_ms,receiver_gap_duration_ms,receiver_first_gap_prev_seq,receiver_first_gap_cur_seq,receiver_first_recovered_seq,receiver_stable_recovered_seq,recovery_seq_trace,old_packets,recovered_packets,blackhole_first_ms,blackhole_stable_ms,old_last_to_recovered_first_ms,old_last_to_recovered_stable_ms,trigger_to_recovered_first_estimate_ms,trigger_to_recovered_stable_estimate_ms,trigger_to_recovered_first_ms,trigger_to_recovered_stable_ms,trigger_to_t_rib_ms,trigger_to_t_rib_any_route_ms,t_rib_any_to_dp_first_ms,t_rib_any_to_dp_stable_ms,frr_zebra_share_to_dp_first_pct,post_rib_to_dp_first_share_pct,frr_zebra_share_to_dp_stable_pct,post_rib_to_dp_stable_share_pct,t_rib_loss_to_t_rib_ms,t_rib_to_dp_first_ms,t_rib_to_dp_stable_ms,t_cp_to_dp_first_ms,t_cp_to_dp_stable_ms,fixed_window_pre_ms,fixed_window_post_ms,fixed_window_window_source,fixed_window_planned_packets,fixed_window_received_packets,fixed_window_loss_packets,fixed_window_loss_rate_pct,tc_blackhole_first_ms,tc_blackhole_stable_ms,tc_old_last_to_recovered_first_ms,tc_old_last_to_recovered_stable_ms,tc_trigger_to_recovered_first_estimate_ms,tc_trigger_to_recovered_stable_estimate_ms,tc_trigger_to_recovered_first_ms,tc_trigger_to_recovered_stable_ms" >"$SUMMARY_CSV"

restore_baseline() {
  local log_path="$1"
  bash -lc "$RESET_BASELINE_CMD" >"$log_path" 2>&1
  sleep "$BASELINE_SETTLE_SEC"
}

append_summary_row() {
  local run_name="$1"
  local run_dir="$2"
  python3 - "$run_name" "$run_dir" >>"$SUMMARY_CSV" <<'PY'
import csv
import json
import sys
from pathlib import Path

run_name = sys.argv[1]
run_dir = Path(sys.argv[2])
snapshot = json.loads((run_dir / "canary_snapshot.json").read_text(encoding="utf-8"))

def q(obj, *keys, default=""):
    cur = obj
    for key in keys:
        if not isinstance(cur, dict):
            return default
        cur = cur.get(key)
        if cur is None:
            return default
    return cur

fields = [
    run_name,
    "ok",
    q(snapshot, "metric_source"),
    int(bool(q(snapshot, "prefault_route_check", "ok", default=False))),
    int(bool(q(snapshot, "prefault_packet_check", "ok", default=False))),
    q(snapshot, "canary", "receive_count"),
    q(snapshot, "canary", "handle_count"),
    q(snapshot, "receiver_recovery", "receiver_packets"),
    int(bool(q(snapshot, "receiver_recovery", "observed_gap", default=False))),
    q(snapshot, "receiver_recovery", "gap_threshold_ms"),
    q(snapshot, "receiver_recovery", "gap_duration_ms"),
    q(snapshot, "receiver_recovery", "first_gap_prev_seq"),
    q(snapshot, "receiver_recovery", "first_gap_cur_seq"),
    q(snapshot, "receiver_recovery", "first_recovered_seq"),
    q(snapshot, "receiver_recovery", "stable_recovered_seq"),
    q(snapshot, "receiver_recovery", "recovery_seq_trace"),
    q(snapshot, "old_path", "packets"),
    q(snapshot, "recovered_path", "packets"),
    q(snapshot, "metrics_ms", "blackhole_first_ms"),
    q(snapshot, "metrics_ms", "blackhole_stable_ms"),
    q(snapshot, "metrics_ms", "old_last_to_recovered_first_ms"),
    q(snapshot, "metrics_ms", "old_last_to_recovered_stable_ms"),
    q(snapshot, "metrics_ms", "trigger_to_recovered_first_estimate_ms"),
    q(snapshot, "metrics_ms", "trigger_to_recovered_stable_estimate_ms"),
    q(snapshot, "metrics_ms", "trigger_to_recovered_first_ms"),
    q(snapshot, "metrics_ms", "trigger_to_recovered_stable_ms"),
    q(snapshot, "metrics_ms", "trigger_to_t_rib_ms"),
    q(snapshot, "metrics_ms", "trigger_to_t_rib_any_route_ms"),
    q(snapshot, "metrics_ms", "t_rib_any_to_dp_first_ms"),
    q(snapshot, "metrics_ms", "t_rib_any_to_dp_stable_ms"),
    q(snapshot, "metrics_ms", "frr_zebra_share_to_dp_first_pct"),
    q(snapshot, "metrics_ms", "post_rib_to_dp_first_share_pct"),
    q(snapshot, "metrics_ms", "frr_zebra_share_to_dp_stable_pct"),
    q(snapshot, "metrics_ms", "post_rib_to_dp_stable_share_pct"),
    q(snapshot, "metrics_ms", "t_rib_loss_to_t_rib_ms"),
    q(snapshot, "metrics_ms", "t_rib_to_dp_first_ms"),
    q(snapshot, "metrics_ms", "t_rib_to_dp_stable_ms"),
    q(snapshot, "metrics_ms", "t_cp_to_dp_first_ms"),
    q(snapshot, "metrics_ms", "t_cp_to_dp_stable_ms"),
    q(snapshot, "receiver_recovery", "fixed_window_loss", "pre_ms"),
    q(snapshot, "receiver_recovery", "fixed_window_loss", "post_ms"),
    q(snapshot, "receiver_recovery", "fixed_window_loss", "window_source"),
    q(snapshot, "receiver_recovery", "fixed_window_loss", "planned_packets"),
    q(snapshot, "receiver_recovery", "fixed_window_loss", "received_packets"),
    q(snapshot, "receiver_recovery", "fixed_window_loss", "loss_packets"),
    q(snapshot, "receiver_recovery", "fixed_window_loss", "loss_rate_pct"),
    q(snapshot, "tc_metrics_ms", "tc_blackhole_first_ms"),
    q(snapshot, "tc_metrics_ms", "tc_blackhole_stable_ms"),
    q(snapshot, "tc_metrics_ms", "old_last_to_recovered_first_ms"),
    q(snapshot, "tc_metrics_ms", "old_last_to_recovered_stable_ms"),
    q(snapshot, "tc_metrics_ms", "trigger_to_recovered_first_estimate_ms"),
    q(snapshot, "tc_metrics_ms", "trigger_to_recovered_stable_estimate_ms"),
    q(snapshot, "tc_metrics_ms", "trigger_to_recovered_first_ms"),
    q(snapshot, "tc_metrics_ms", "trigger_to_recovered_stable_ms"),
]

writer = csv.writer(sys.stdout)
writer.writerow(["" if value == "" else value for value in fields])
PY
}

for i in $(seq 1 "$RUNS"); do
  run_name="$(printf "run_%02d" "$i")"
  run_dir="$OUTDIR/$run_name"
  mkdir -p "$run_dir"

  restore_baseline "$run_dir/reset_before.log"

  if bash "$SINGLE_RUN_SCRIPT" \
    "$run_dir" "$SRC_PID" "$DST_PID" "$SRC_IP" "$DST_IP" "$SRC_PORT" "$DST_PORT" "$OLD_IF" "$NEW_IF" "$CANARY_PREFIX" \
    >"$run_dir/run.stdout.log" 2>&1; then
    echo "$run_name,ok,$run_dir" >>"$STATUS_CSV"
    append_summary_row "$run_name" "$run_dir"
  else
    echo "$run_name,failed,$run_dir" >>"$STATUS_CSV"
    echo "run $run_name failed; see $run_dir" >&2
    exit 1
  fi
done

echo "repeat results written to $OUTDIR"
