# FIBypass Stale Window Measurement

## Scope

This scheme measures stale-window / dataplane recovery for the FPM-to-eBPF dataplane (`FIBypass`).

## Canonical Files

- `run_canary_cp_dp_test.sh`: single-run CP/DP canary measurement
- `run_canary_cp_dp_repeat.sh`: repeated measurement wrapper
- `run_kcorridor_measurement.sh`: one-shot prefixed-corridor wrapper for prepare + single/repeat
- `udp_canary.py`: lightweight UDP sender / receiver
- `setup_canary_bpf.sh`: loads and pins the tc/eBPF canary program
- `poll_zebra_rib.py`: polls selected Zebra RIB path during the fault
- `inspect_canary_measurement.py`: assembles agent + BPF + RIB evidence into a result snapshot
- `restore_kcorridor_baseline.py`: restore helper for the preserved corridor topology
- `fault_kcorridor.sh`: fault trigger helper for the corridor experiments

## Measurement Method

### Main dataplane metric

The primary dataplane metric is receiver-side end-to-end packet-loss / packet-recovery timing, derived from UDP canary packets:

- user space sends lightweight UDP probes at a controlled `pps`
- the `dst` receiver log records the last prefault packet timestamp
- the same receiver log records the first post-fault recovered packet and the stable-recovered point

The canonical dataplane outputs are:

- `blackhole_first_ms`
- `blackhole_stable_ms`

Compatibility aliases remain available in some artifacts:

- `old_last_to_recovered_first_ms`
- `old_last_to_recovered_stable_ms`

Receiver-side gap / interval thresholds should be reduced as far as runtime cost allows; if performance permits, prefer thresholds at or below `1ms`. Threshold-based event detection is only a helper for identifying a recovery event, not the final dataplane conclusion.

This avoids the coarse granularity and extra userspace parsing overhead of ICMP-only probing while keeping the final measurement anchored at the end-to-end receiver.

### Control-plane / agent decomposition

The pipeline also records:

- agent-side canary receive / handle timestamps via `/admin/canary`
- Zebra RIB selected-route changes via `poll_zebra_rib.py`
- dataplane recovered-first / recovered-stable via `canary_stats_map` and `canary_runtime_map`

Recommended figure-ready metrics:

- `trigger_to_t_rib_any_route_ms`
- `t_rib_any_to_dp_first_ms`

Trigger-relative timing remains useful for control-plane / orchestration estimation:

- `trigger_to_recovered_first_estimate_ms`
- `trigger_to_recovered_stable_estimate_ms`

Compatibility aliases remain available in some artifacts:

- `trigger_to_recovered_first_ms`
- `trigger_to_recovered_stable_ms`

However, any result that uses `trigger_to_*` values must explicitly label them as trigger-relative estimates rather than true dataplane blackhole duration.

## Usage

### Required Inputs

- `OUT_DIR`: output directory for this run batch
- `SRC_PID`, `DST_PID`: source and destination namespace PIDs
- `SRC_IP`, `DST_IP`, `SRC_PORT`, `DST_PORT`: canary flow definition
- `OLD_IF`, `NEW_IF`, `CANARY_PREFIX`: old path, candidate recovered path, and the canary prefix
- required environment such as `RESET_BASELINE_CMD` and `TRIGGER_CMD`

### Recommended One-Shot Entry

For the prefixed `kcorrsmoke-` corridor, the simplest operator path is now:

1. prepare runtime
2. run single or repeat measurement

Use the wrapper:

```bash
sudo bash scripts/measurements/stale_window/fibypass/run_kcorridor_measurement.sh single /tmp/fibypass_single_one_shot
sudo bash scripts/measurements/stale_window/fibypass/run_kcorridor_measurement.sh repeat /tmp/fibypass_repeat_one_shot 3
```

By default this wrapper:

- runs `prepare_kcorridor_env.sh`
- resolves `kcorrsmoke-S36_11` and `kcorrsmoke-S37_11`
- exports the standard baseline / trigger commands
- runs either `run_canary_cp_dp_test.sh` or `run_canary_cp_dp_repeat.sh`

Set `PREPARE_FIRST=0` if the runtime is already known-good and you only want to execute the measurement phase.

### Recommended Prepare Entry

If you want to prepare first and run later, use:

```bash
sudo bash scripts/measurements/stale_window/fibypass/prepare_kcorridor_env.sh
```

This prepare entry performs the runtime sequence that must stay consistent for FIBypass measurements:

- rebuild `/sys/fs/bpf/fpm_agent`
- restart `fpm-agent` and verify `full` mode
- re-attach router tc programs for `fpm=kcorrsmoke`
- restore strict corridor baseline
- verify a minimal UDP baseline probe

### Runtime Preconditions

Before treating any result as a real dataplane result, verify:

- the agent is in `full` mode rather than `log-only`
- `/sys/fs/bpf/fpm_agent` has been pinned successfully
- router tc programs are attached on the target FIBypass topology

Useful checks:

```bash
curl -fsS http://127.0.0.1:2621/admin/fib | head
tail -n 20 /tmp/kcorrsmoke-agent.log
docker exec <src-router> tc filter show dev dummy0 egress
```

If the agent starts in `log-only` mode, `summary.stdout.json` can still be produced, but `recovered_path` and `manager_profile` will not represent a real BPF dataplane update.

### 1. Prepare

Prepare the FIBypass topology, make sure the agent and canary dataplane are ready, and resolve source and destination PIDs:

```bash
SRC_PID="$(docker inspect -f '{{.State.Pid}}' S36_11)"
DST_PID="$(docker inspect -f '{{.State.Pid}}' S37_11)"
```

Before running, define the two control commands used by the harness:

- `RESET_BASELINE_CMD`: restores the prefault baseline before a run
- `TRIGGER_CMD`: injects the fault under test

For the prefixed corridor workflow, prefer the single prepare entry above instead of manually reproducing these steps each time.

### 2. Single Run

```bash
SRC_PID="$(docker inspect -f '{{.State.Pid}}' S36_11)"
DST_PID="$(docker inspect -f '{{.State.Pid}}' S37_11)"

sudo env \
  RESET_BASELINE_CMD='python3 scripts/measurements/stale_window/fibypass/restore_kcorridor_baseline.py' \
  TRIGGER_CMD='bash scripts/measurements/stale_window/fibypass/fault_kcorridor.sh 3' \
  CANARY_TABLE=254 \
  RIB_CHECK_IF=vS36_11_S37_11 \
  BASELINE_SETTLE_SEC=4 \
  BASELINE_READY_TIMEOUT_SEC=12 \
  RIB_READY_TIMEOUT_SEC=180 \
  ROUTE_READY_TIMEOUT_SEC=180 \
  bash scripts/measurements/stale_window/fibypass/run_canary_cp_dp_test.sh \
  /tmp/fibypass_single \
  "$SRC_PID" "$DST_PID" \
  10.36.11.1 10.37.11.1 \
  43003 43003 \
  vS36_11_S37_11 vS36_11_S36_10 \
  10.37.11.1/32
```

### Prefixed Corridor Example

For the prefixed `kcorrsmoke-` corridor used in smoke validation:

```bash
SRC_PID="$(docker inspect -f '{{.State.Pid}}' kcorrsmoke-S36_11)"
DST_PID="$(docker inspect -f '{{.State.Pid}}' kcorrsmoke-S37_11)"

sudo env \
  RESET_BASELINE_CMD='env KCORRIDOR_CONTAINER_PREFIX=kcorrsmoke- python3 scripts/measurements/stale_window/fibypass/restore_kcorridor_baseline.py' \
  TRIGGER_CMD='env KCORRIDOR_CONTAINER_PREFIX=kcorrsmoke- bash scripts/measurements/stale_window/fibypass/fault_kcorridor.sh 3' \
  CANARY_TABLE=254 \
  RIB_CHECK_IF=vS36_11_S37_11 \
  BASELINE_SETTLE_SEC=4 \
  BASELINE_READY_TIMEOUT_SEC=12 \
  RIB_READY_TIMEOUT_SEC=180 \
  ROUTE_READY_TIMEOUT_SEC=180 \
  bash scripts/measurements/stale_window/fibypass/run_canary_cp_dp_test.sh \
  /tmp/fibypass_single_kcorrsmoke_full \
  "$SRC_PID" "$DST_PID" \
  10.36.11.1 10.37.11.1 \
  43003 43003 \
  vS36_11_S37_11 vS36_11_S36_10 \
  10.37.11.1/32
```

This smoke path has been validated in `full` mode with:

- `recovered_path.packets = 9151`
- `t_cp_to_dp_first_ms = 37.8598`
- `t_cp_to_dp_stable_ms = 41.829979`

### 3. Repeat Run

```bash
SRC_PID="$(docker inspect -f '{{.State.Pid}}' S36_11)"
DST_PID="$(docker inspect -f '{{.State.Pid}}' S37_11)"

sudo env \
  RESET_BASELINE_CMD='python3 scripts/measurements/stale_window/fibypass/restore_kcorridor_baseline.py' \
  TRIGGER_CMD='bash scripts/measurements/stale_window/fibypass/fault_kcorridor.sh 3' \
  CANARY_TABLE=254 \
  RIB_CHECK_IF=vS36_11_S37_11 \
  BASELINE_SETTLE_SEC=4 \
  BASELINE_READY_TIMEOUT_SEC=12 \
  RIB_READY_TIMEOUT_SEC=180 \
  ROUTE_READY_TIMEOUT_SEC=180 \
  bash scripts/measurements/stale_window/fibypass/run_canary_cp_dp_repeat.sh \
  /tmp/fibypass_repeat \
  10 \
  "$SRC_PID" "$DST_PID" \
  10.36.11.1 10.37.11.1 \
  43003 43003 \
  vS36_11_S37_11 vS36_11_S36_10 \
  10.37.11.1/32
```

### 4. Read Outputs

- `canary_snapshot.json`
- `canary_summary.csv`
- `summary.stdout.json`
- `profile_snapshot.json`
- `prefault_route_check.json`
- `prefault_rib_check.json`
- `prefault_packet_check.json`
- `receiver.csv`
- `repeat_status.csv`
- `repeat_summary.csv`

### Key Knobs

- `PPS`: UDP canary packet rate
- `PRE_SEC`, `SEND_SEC`, `POST_SEC`: pre-fault, active send, and post-fault windows
- `STABLE_N`: recovered packets required for stable recovery
- `BASELINE_SETTLE_SEC`, `BASELINE_READY_TIMEOUT_SEC`: prefault baseline timing
- `ROUTE_READY_TIMEOUT_SEC`, `RIB_READY_TIMEOUT_SEC`: control-plane readiness timeouts
- `CANARY_TABLE`, `RIB_CHECK_IF`: route-table and RIB helper settings

## Notes

- The shared UDP runner intentionally skips attaching the canary tc program to `dummy0` unless `OLD_IF=dummy0`. Attaching the canary on `dummy0` in the common corridor case can shadow the router tc program and break forwarding.
- If you re-run `setup-bpf.sh`, make sure the agent is restarted or otherwise re-verified to still be in `full` mode before trusting the next measurement batch.

## When To Use

Use this scheme when the dataplane under test is the FPM-to-eBPF path and container `ip route get` is no longer the dataplane source of truth.
