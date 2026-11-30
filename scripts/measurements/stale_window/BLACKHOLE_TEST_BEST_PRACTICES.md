# Blackhole Test Best Practices

## Goal

This document describes a clean, repeatable workflow for FIBypass and kernel
blackhole measurements in the shared stale-window testbed.

The emphasis is on:

- reproducible setup
- receiver-side recovery as the primary metric
- explicit bad-sample filtering
- deterministic cleanup after each run

## 1. Start From a Clean Measurement Scope

Before each measurement batch:

- remove residual canary BPF pin objects
- remove temporary tc filters created by prior runs
- terminate leftover sender, receiver, and helper processes
- ensure the target topology and dataplane program are already in the intended state

The measurement phase should only observe the target dataplane state. It should
not mix in control-plane reconfiguration, BPF hot swapping, or partial topology
rebuilds.

## 2. Keep the Dataplane Stable During Measurement

Once a measurement batch starts:

- do not rebuild containers
- do not replace the active BPF program
- do not restart the agent mid-run
- do not change route-install policy mid-run

If the dataplane needs to change, end the batch, clean the measurement scope,
re-establish the runtime, and then start a fresh batch.

## 3. Require Prefault Baseline Checks

Every run should pass both prefault checks before the trigger is accepted:

- `prefault_route_check`
- `prefault_packet_check`

Interpretation:

- route check confirms the expected prefault path is selected
- packet check confirms prefault packets are actually observed on the old path

If either check fails, the run should not be treated as a valid blackhole sample.

## 4. Use Receiver Recovery as the Primary Blackhole Metric

The primary measurement should come from the receiver-side sequence stream:

- `blackhole_first_ms`
- `blackhole_stable_ms`

These values are preferred because they reflect when packets are truly received
again by the application-facing observer.

Receiver-side recovery should be derived from sequence gaps and recovery, rather
than from sender-side assumptions alone.

## 5. Treat TC-Side Timing as Secondary Evidence

The following values are still useful:

- `tc_blackhole_first_ms`
- `tc_blackhole_stable_ms`

But they should be used as supporting dataplane timing, not as the main result,
because they can exist even when receiver-side recovery is incomplete or absent.

## 6. Track Packet Quality Alongside Recovery Time

For each run, always inspect:

- `receiver_packets`
- `receiver_observed_gap`
- `fixed_window_loss_rate_pct`

These fields help distinguish:

- a healthy recovery sample
- a partial recovery sample
- a run where dataplane timing exists but end-to-end reception is still abnormal

## 7. Exclude Bad Samples Explicitly

A run should be marked as a bad sample if any of the following occurs:

- receiver-side blackhole metrics are missing
- `receiver_observed_gap` is false when a blackhole sample is expected
- receiver packet volume is abnormally low compared with healthy runs in the same batch
- fixed-window loss is clearly inconsistent with the rest of the batch
- prefault baseline checks fail

Bad samples may still be retained in raw output, but they should be excluded
from the primary aggregate summary.

## 8. Report Both Raw and Filtered Aggregates

For each batch, report:

- aggregate over all completed runs
- aggregate after excluding bad samples

This keeps the raw experiment record intact while also providing a stable view
of the dataplane behavior.

## 9. Use These Files as the Ground Truth

Batch-level status and summary:

- `repeat_status.csv`
- `repeat_summary.csv`

Per-run evidence:

- `summary.stdout.json`
- `prefault_route_check.json`
- `prefault_packet_check.json`
- `receiver.csv`
- `rib_poll_summary.json`

If stdout contains wrapper noise or JSON parsing warnings, rely on the written
artifacts above rather than terminal text alone.

## 10. Clean Up Immediately After the Batch

After the batch finishes:

- remove temporary canary BPF pin objects
- remove temporary tc filters
- stop sender and receiver helper processes
- verify that no transient measurement process remains attached to the topology

Cleanup should return the environment to a neutral runtime state so that the
next batch starts from a known-good baseline.

## Recommended Operating Principle

The most reliable workflow is:

1. prepare a clean scope
2. confirm prefault route and packet baseline
3. run the measurement on a stable dataplane
4. use receiver recovery as the primary blackhole result
5. exclude bad samples explicitly
6. clean the measurement scope immediately after completion
