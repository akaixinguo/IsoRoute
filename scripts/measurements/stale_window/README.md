# Stale Window Measurements

This directory is the canonical home for dataplane stale-window measurements.

## Layout

- `kernel/`: kernel-route-install dataplane measurement, now driven by the shared UDP canary harness
- `fibypass/`: FPM-to-eBPF dataplane measurement, also driven by the shared UDP canary harness plus agent-side inspection
- `share/`: common UDP harness and shared terminology

## Unified Usage Shape

Both schemes now expose the same operator-facing flow:

1. `Prepare`
2. `Single Run`
3. `Repeat Run`
4. `Read Outputs`

The scheme-specific topology and inspection steps still differ, but the measurement contract is now aligned:

- restore a known prefault baseline
- pick one output directory per batch
- run a single-shot or repeated UDP measurement
- read per-run and summary artifacts from that output directory

## Shared Harness

The common dataplane runner is `scripts/measurements/stale_window/share/run_udp_canary_test.sh`.

It is responsible for:

- loading and pinning the UDP canary tc/eBPF program
- sending and receiving lightweight UDP probes
- gating on prefault route and packet readiness
- recording recovered-first and recovered-stable dataplane timestamps

`kernel/` and `fibypass/` wrap this same runner and add only the scheme-specific control-plane logic around it.

The measurement policy is:

- dataplane results are always expressed as end-to-end packet-loss / packet-recovery timing at the receiver
- trigger-relative timing is allowed only as explicitly labeled control-plane / orchestration estimation
- receiver-side gap / interval thresholds should be kept as small as practical, ideally `<= 1ms` when runtime cost allows

## Parity Model

The intended comparison model is:

- same container-network architecture
- same fault/recovery measurement contract
- different dataplane backend only

In the current repository, the shared UDP dataplane measurement is already unified, but topology builders and fault helpers are still not fully converged:

- `kernel/` still builds the preserved OSPF observation topology and derives representative flows from `meta.env`
- `fibypass/` still uses the prefixed `kcorrsmoke-` corridor prepare / baseline / fault helpers

## Canonical Entry Points

### Kernel

- `Prepare`: `scripts/measurements/stale_window/kernel/run_ospf_clean_build.sh`
- `Single Run`: `scripts/measurements/stale_window/kernel/run_ospf_fault_recovery_test.sh`
- `Repeat Run`: `scripts/measurements/stale_window/kernel/run_ospf_representative_flowset.sh`
- `Controller`: `scripts/measurements/stale_window/kernel/ospf_udp_measurement.py`

### FIBypass

- `Prepare`: `scripts/measurements/stale_window/fibypass/prepare_kcorridor_env.sh`
- `Single Run`: `scripts/measurements/stale_window/fibypass/run_canary_cp_dp_test.sh`
- `Repeat Run`: `scripts/measurements/stale_window/fibypass/run_canary_cp_dp_repeat.sh`
- `Inspector`: `scripts/measurements/stale_window/fibypass/inspect_canary_measurement.py`

## Scheme Mapping

| Step | Kernel | FIBypass |
| --- | --- | --- |
| Prepare | build or restore OSPF topology | prepare corridor runtime, restart agent, restore baseline |
| Single Run | `run_ospf_fault_recovery_test.sh` | `run_canary_cp_dp_test.sh` |
| Repeat Run | `run_ospf_representative_flowset.sh` | `run_canary_cp_dp_repeat.sh` |
| Main DP Metric | `old_last_to_recovered_first_ms` / `old_last_to_recovered_stable_ms` from receiver UDP timing | `old_last_to_recovered_first_ms` / `old_last_to_recovered_stable_ms` from receiver UDP timing |
| Topology Source | generated preserved OSPF observation topology via `meta.env` | fixed prefixed corridor helpers |
| Fault Source | derived from `fault_node_a` / `fault_node_b` metadata | hard-coded corridor link-down helper |
| Extra CP Evidence | route-device changes around the fault | agent canary timestamps, Zebra RIB switch, BPF/profile snapshots |
| Scheme Doc | `kernel/README.md` | `fibypass/README.md` |

## Convergence Checklist

To reach the intended "same topology, different dataplane backend only" state, the next practical steps are:

1. define one shared topology description format instead of `meta.env` on one side and corridor constants on the other
2. define one shared fault description format instead of generated fault metadata on one side and `fault_kcorridor.sh` on the other
3. let both schemes select flows from the same topology/fault description
4. keep only the dataplane attach / inspection layer scheme-specific

## Compatibility

Legacy paths under `scripts/measurements/`, `scripts/measurements/ospf_blackhole_pipeline/`, and `scripts/measurements/canary/` are kept as wrappers where practical.

Some legacy file names and CSV column names outside `stale_window/` still mention `blackhole` or older ICMP-era terminology. New measurement work should use the canonical paths in this directory.
