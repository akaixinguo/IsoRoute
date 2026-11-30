# Shared Notes

## Common Principles

- Run only one stale-window experiment at a time.
- Rebuild or restore topology before comparing different schemes when images or dataplanes differ.
- Always verify the prefault baseline before injecting a fault.
- Treat the main stale-window metric as "fault observed to valid forwarding restored".

## Common Usage Terms

- `Prepare`: build or restore the correct topology and confirm prefault baseline
- `Single Run`: execute one fault/recovery measurement batch into one output directory
- `Repeat Run`: execute multiple single runs and generate stability summaries
- `Read Outputs`: inspect the scheme-specific summary CSV/JSON files under the output directory

## Shared Harness

Both schemes now use the same UDP dataplane runner:

- `run_udp_canary_test.sh`: drives prefault gating, packet send/receive, fault trigger timing, and BPF-map collection
- `udp_canary.py`: lightweight UDP sender / receiver used by both `kernel` and `fibypass`
- `inspect_udp_canary_measurement.py`: common summary builder for dataplane-side packet and timing evidence

The main stale-window dataplane outputs are aligned across schemes:

- `blackhole_first_ms`
- `blackhole_stable_ms`
- compatibility aliases:
  - `old_last_to_recovered_first_ms`
  - `old_last_to_recovered_stable_ms`
- prefault route / packet gating artifacts under the per-run output directory

Trigger-relative fields such as `trigger_to_recovered_first_estimate_ms` and `trigger_to_recovered_stable_estimate_ms` are auxiliary control-plane / orchestration estimates only.

## Current Split

- `kernel`: uses the shared UDP runner around the preserved OSPF topology; the kernel FIB remains the dataplane source of truth.
- `fibypass`: uses the same shared UDP runner, then adds agent-side canary timestamps, Zebra RIB polling, and BPF/profile inspection for the FPM-to-eBPF dataplane.

## Target Shape

The intended comparison model is:

- same container-network architecture
- same fault and flow measurement contract
- different dataplane backend only: kernel FIB vs FIBypass eBPF

The current repository is closer to that target than before because the primary dataplane measurement is already shared UDP, but the topology and fault helpers are still scheme-specific.
