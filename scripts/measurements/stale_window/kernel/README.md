# Kernel Stale Window Measurement

## Scope

This scheme measures stale-window / recovery timing for the conventional kernel-route-install dataplane.

The current `stale_window/kernel` entry points no longer use ICMP as the primary dataplane probe. They wrap the shared UDP canary harness and keep the older OSPF-topology orchestration around it.

## Canonical Files

- `run_ospf_clean_build.sh`: clean build of the preserved OSPF topology
- `run_ospf_fault_recovery_test.sh`: UDP single-run entry
- `run_ospf_representative_flowset.sh`: UDP repeated-measurement entry
- `run_kernel_measurement.sh`: one-shot wrapper for build + single/repeat
- `ospf_udp_measurement.py`: kernel-specific controller that selects representative flows and invokes the shared UDP harness

Legacy helpers such as `ospf_measurement_controller.py` and `parse_multiflow_ping_logs.py` still exist for older ICMP-era workflows, but they are no longer the canonical `stale_window/kernel` path.

## Measurement Method

### Main dataplane metric

`ospf_udp_measurement.py` now writes `trigger_times.json` from inside `trigger_cmd()` (before the `ip link down` calls), matching fibypass's `TRIGGER_PRIME_CMD` contract. `share/inspect_udp_canary_measurement.py` derives `blackhole_first_ms` / `blackhole_stable_ms` from `receiver.csv` via the shared `inspect_udp_receiver_recovery` helper, the same code path fibypass uses. Source-side tc/BPF timing is kept only under `tc_metrics_ms` as an auxiliary cross-check.

The primary dataplane metrics are receiver-side end-to-end packet-loss / packet-recovery timings, measured from the shared UDP receiver log:

- `blackhole_first_ms`
- `blackhole_stable_ms`

Compatibility aliases remain available in some artifacts:

- `old_last_to_recovered_first_ms`
- `old_last_to_recovered_stable_ms`

They are derived from:

- the shared UDP sender / receiver
- the last prefault packet seen at `dst`
- the first post-fault recovered packet, plus the stable-recovered point
- strict prefault route and packet gating before each run

The receiver-side gap / interval threshold should be kept as small as practical. The shared harness now defaults to `PPS=2000` (0.5ms nominal packet interval) with `--receiver-min-gap-ms=1.0` and `--receiver-gap-factor=3.0`, so the effective gap threshold is at or below `1ms` under normal jitter. Threshold-based recovery detection is only a helper for finding a recovery event; the canonical dataplane conclusion should still be expressed as end-to-end loss / recovery duration.

### Control-plane / trigger estimates

The wrapper also records trigger-relative estimates for system decomposition:

- `trigger_to_recovered_first_ms`
- `trigger_to_recovered_stable_ms`

Preferred names in newer summaries:

- `trigger_to_recovered_first_estimate_ms`
- `trigger_to_recovered_stable_estimate_ms`

These are useful as control-plane / orchestration estimates, but they are not the canonical dataplane blackhole duration. Any report or figure using `trigger_to_*` values must label them explicitly as trigger-relative estimates.

### Supporting context

The wrapper also records:

- the chosen representative flowset around the faulted link
- the route device selected before the fault for each source/destination pair
- per-flow packet counts on the old path and recovered path

## Shared vs Specific

### Already shared with `fibypass`

The primary stale-window dataplane measurement is already aligned with `fibypass`:

- both schemes use the shared UDP runner in `../share/run_udp_canary_test.sh`
- both schemes use the same UDP sender / receiver and the same dataplane timing contract
- both schemes should treat receiver-side loss / recovery timing as the main dataplane metric

### Still kernel-specific

The current `kernel` path still keeps these scheme-specific layers:

- `run_ospf_clean_build.sh` builds the preserved OSPF observation topology and emits `meta.env`
- `precheck_faultadj_flowset.sh` gates on kernel-route readiness in that generated topology
- `ospf_udp_measurement.py` derives representative flows from `meta.env`
- the fault trigger is generated from `fault_node_a` / `fault_node_b` plus their corresponding interfaces in `meta.env`

### Not yet converged with `fibypass`

If the goal is "same container-network architecture, different dataplane backend only", these differences still remain:

- `kernel` uses the generated `oidexp-o*` preserved topology, while `fibypass` still uses the fixed `kcorrsmoke-` corridor helpers
- `kernel` derives flows from observation-grid metadata, while `fibypass` currently measures one fixed corridor flow pair by default
- `kernel` treats the kernel FIB as the forwarding source of truth, while `fibypass` adds agent-side and BPF-side evidence on top of the shared UDP dataplane timing

## Usage

### Recommended One-Shot Entry

For the simplest operator workflow, use the wrapper:

```bash
sudo env SCALE=1 \
  bash scripts/measurements/stale_window/kernel/run_kernel_measurement.sh \
  single /tmp/ospf_kernel_one_shot

sudo env SCALE=1 FLOWSET_MODE=fault_adjacent \
  bash scripts/measurements/stale_window/kernel/run_kernel_measurement.sh \
  repeat /tmp/ospf_kernel_one_shot 3
```

The kernel stale-window path now defaults to `OBS_STATIC_ROUTES=0`, which means the earlier large-scale redistributed static `/24` injection is disabled unless you explicitly opt in again.

For a lightweight smoke run that exercises the default kernel dataplane closure:

```bash
sudo env SCALE=1 \
  bash scripts/measurements/stale_window/kernel/run_kernel_measurement.sh \
  single /tmp/ospf_kernel_smoke

sudo env PREPARE_FIRST=0 \
  META_ENV_PATH=/tmp/ospf_kernel_smoke/build/scale_0001/meta.env \
  bash scripts/measurements/stale_window/kernel/run_kernel_measurement.sh \
  repeat /tmp/ospf_kernel_smoke_repeat 2
```

By default this wrapper:

- runs `run_ospf_clean_build.sh`
- resolves the generated `meta.env`
- waits for `precheck_faultadj_flowset.sh` to confirm kernel-route readiness
- runs either single or repeat UDP measurement

Set `PREPARE_FIRST=0` and provide `META_ENV_PATH=...` if you already have a preserved topology.
If you intentionally re-enable additional static-route load, tune `FLOW_BASELINE_READY_TIMEOUT_SEC` upward when per-flow baseline restoration is slow.

### Required Inputs

- `OUT_DIR`: output directory for this run batch
- `META_ENV`: the `meta.env` file for the target preserved topology
- optional knobs such as `FLOWSET_MODE`, `REPEATS`, `UDP_PORT_BASE`, `PPS`, `SEND_SEC`, `POST_SEC`

### 1. Prepare

Build or restore the preserved OSPF topology and make sure the referenced `META_ENV` exists:

```bash
sudo bash scripts/measurements/stale_window/kernel/run_ospf_clean_build.sh /tmp/ospf_clean_build
```

### 2. Single Run

Use the single-run entry when you want one UDP recovery batch over the representative flowset:

```bash
sudo env \
  FLOWSET_MODE=fault_edge_only \
  bash scripts/measurements/stale_window/kernel/run_ospf_fault_recovery_test.sh \
  /tmp/ospf_kernel_single \
  /absolute/path/to/meta.env
```

### 3. Repeat Run

Use the repeated entry when you want stability statistics across multiple UDP runs:

```bash
sudo env \
  FLOWSET_MODE=fault_adjacent \
  REPEATS=5 \
  PPS=1000 \
  SEND_SEC=10 \
  POST_SEC=2 \
  bash scripts/measurements/stale_window/kernel/run_ospf_representative_flowset.sh \
  /tmp/ospf_kernel_udp \
  /absolute/path/to/meta.env
```

### 4. Read Outputs

Important files:

- `per_flow_udp.csv`: per-flow single-run summary
- `all_repeats_per_flow.csv`: per-flow repeated-run summary
- `flow_stability_summary.csv`: aggregate recovery stats by flow
- `run_XXX/flowset.csv`: actual flowset selected for that run
- `run_XXX/<flow_id>/udp_canary_snapshot.json`: detailed per-flow dataplane snapshot

### Key Knobs

- `FLOWSET_MODE`: `fault_edge_only`, `fault_adjacent`, or `all`
- `REPEATS`: repeat count for the repeated entry
- `UDP_PORT_BASE`: base port used to derive per-flow UDP ports
- `PPS`: UDP probe packet rate
- `SEND_SEC`, `POST_SEC`: active send and post-fault observation windows
- `STABLE_N`: recovered packets required for stable recovery

## Notes

- `ospf_udp_measurement.py` currently validates only the preserved `3x22` observation domain topology.
- Some surrounding scripts and output names elsewhere in the repository still use older `blackhole` terminology; the canonical dataplane measurement here is UDP recovery timing.

## When To Use

Use this scheme when the dataplane under test is the conventional FRR/kernel route-install path and you want results that are directly comparable with the UDP-based `fibypass` workflow.
