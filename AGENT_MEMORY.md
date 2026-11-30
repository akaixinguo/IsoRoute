# Agent Memory

This file is the mandatory session memory for work in this repository.
Every future session should read this file before proposing design or code changes.

## Hard Constraints

1. No lock on hot path.
   - The user explicitly requires `no lock` for different router/cookie flows.
   - Do not introduce `mutex`, `rwmutex`, or any other shared-lock design on the hot path of receive, dispatch, parse, or eBPF map install.
   - If a design adds shared locking to executor ingress, mailbox scheduling, route handling, or per-cookie processing, treat it as invalid unless the user explicitly relaxes the constraint.

2. Ordering and parallelism model.
   - Same router/cookie must remain ordered.
   - Different router/cookie may run in parallel.
   - Executor count is determined by configured parallelism, typically CPU core count.

3. Performance judgment rule.
   - For eBPF map throughput, use `bpftrace` results, not wall time, as the main performance metric.
   - Wall time may be used only as supporting context for pure `fpm-agent` component behavior.
   - Wall-only runs are allowed only for hotspot localization or coordination-shape inspection, and must never be used as the final throughput conclusion.
   - If the user asks to judge performance, scaling, throughput, or to "continue" an already-established throughput investigation, default to a matching `bpftrace` run first rather than a wall-only run.
   - Do not present wall-only numbers as if they validate or replace `bpftrace` evidence.

4. Optimization direction.
   - Prefer low-copy, low-coordination, lock-free or single-writer designs.
   - Avoid "simple locked ring queue" style changes on hot path.
   - When testing a queueing or scheduling idea, keep data movement and shared coordination minimal.

## Confirmed Lessons

1. A mutex-protected ingress ring was a wrong direction.
   - It violated the user's `no lock` requirement.
   - It also regressed throughput in testing.

2. The current work should prioritize:
   - preserving per-cookie ordering,
   - preserving cross-cookie parallelism,
   - minimizing data copying,
   - minimizing coordination overhead,
   - avoiding shared locks on hot path.

3. The user explicitly reminded that `bpftrace` is mandatory for throughput judgment.
   - Do not forget this in follow-up sessions.
   - If a new probe is run for the same scaling investigation, pair it with `bpftrace` unless the user explicitly asks for observability-only localization.

## Session Handoff Rule

When continuing work in this repository:

1. Read this file first.
2. Carry these constraints into the session summary/handoff.
3. If a proposed change risks violating any hard constraint, stop and call it out explicitly before coding.
