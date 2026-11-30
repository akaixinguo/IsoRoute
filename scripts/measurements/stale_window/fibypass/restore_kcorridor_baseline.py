#!/usr/bin/env python3

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import urllib.request


FAULT_NODE_A = os.environ.get("FAULT_NODE_A", "")
FAULT_NODE_B = os.environ.get("FAULT_NODE_B", "")
FAULT_DEV_A = os.environ.get("FAULT_DEV_A", "")
FAULT_DEV_B = os.environ.get("FAULT_DEV_B", "")
EXPECTED_IF = os.environ.get("EXPECTED_IF", "")
SRC_CONTAINER = os.environ.get("SRC_CONTAINER", FAULT_NODE_A)
CANARY_PREFIX = os.environ.get("CANARY_PREFIX", "")
DEADLINE = time.time() + float(os.environ.get("BASELINE_RESTORE_TIMEOUT_SEC", "180"))


def require(name: str, value: str) -> str:
    if not value:
        raise SystemExit(f"missing required environment: {name}")
    return value


def run(*args, check: bool = True) -> str:
    result = subprocess.run(args, text=True, capture_output=True, check=False)
    if check and result.returncode != 0:
        raise SystemExit(f"command failed: {' '.join(args)}\n{result.stderr or result.stdout}")
    return result.stdout


def bring_fault_link_up() -> None:
    run("docker", "exec", require("FAULT_NODE_A", FAULT_NODE_A), "ip", "link", "set", "dev", require("FAULT_DEV_A", FAULT_DEV_A), "up")
    run("docker", "exec", require("FAULT_NODE_B", FAULT_NODE_B), "ip", "link", "set", "dev", require("FAULT_DEV_B", FAULT_DEV_B), "up")


# #region debug-point A:baseline-restore
def report_debug_event(hypothesis_id: str, message: str, data: dict[str, object]) -> None:
    url = "http://127.0.0.1:7777/event"
    session_id = "fibypass-lr-regression"
    try:
        with open(".dbg/fibypass-lr-regression.env", "r", encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("DEBUG_SERVER_URL="):
                    url = line.split("=", 1)[1].strip()
                elif line.startswith("DEBUG_SESSION_ID="):
                    session_id = line.split("=", 1)[1].strip()
    except Exception:
        pass
    payload = {
        "sessionId": session_id,
        "runId": "pre-fix",
        "hypothesisId": hypothesis_id,
        "location": "restore_kcorridor_baseline.py",
        "msg": message,
        "data": data,
    }
    try:
        urllib.request.urlopen(
            urllib.request.Request(
                url,
                data=json.dumps(payload).encode(),
                headers={"Content-Type": "application/json"},
            ),
            timeout=1,
        ).read()
    except Exception:
        pass
# #endregion


def link_state(node: str, dev: str) -> tuple[bool, str]:
    out = run("docker", "exec", node, "ip", "-j", "link", "show", "dev", dev, check=False)
    try:
        payload = json.loads(out)
    except Exception:
        return False, "bad-json"
    if not isinstance(payload, list) or not payload:
        return False, "missing-link"
    entry = payload[0]
    flags = set(entry.get("flags") or [])
    operstate = str(entry.get("operstate") or "")
    if "UP" in flags and operstate.upper() == "UP":
        return True, "ok"
    return False, f"flags={sorted(flags)} operstate={operstate}"


def route_back() -> tuple[bool, str]:
    out = run(
        "docker",
        "exec",
        require("SRC_CONTAINER", SRC_CONTAINER),
        "vtysh",
        "-c",
        f"show ip route {require('CANARY_PREFIX', CANARY_PREFIX)} json",
        check=False,
    )
    try:
        obj = json.loads(out)
    except Exception:
        return False, "bad-json"
    entries = obj.get(CANARY_PREFIX) or []
    for route in entries:
        if not route.get("selected"):
            continue
        for nh in route.get("nexthops") or []:
            if nh.get("active") and nh.get("interfaceName") == require("EXPECTED_IF", EXPECTED_IF):
                return True, "ok"
    return False, "route-not-back"


def dataplane_back() -> tuple[bool, str]:
    """Confirm the agent's own eBPF forwarding table (not just zebra RIB)
    is actually egressing probe traffic on EXPECTED_IF.

    Zebra RIB and the agent's inner_fib_map can be out of sync for a short
    window after repeated fault/restore cycles: RIB may already show the
    expected next hop while the agent has not yet applied the matching FPM
    update, so traffic keeps going out the wrong (recovery) interface. A
    route-only check cannot see this, so actively send a probe packet and
    capture its egress interface with tcpdump inside the source netns,
    the same way this regression was diagnosed manually.
    """
    src_pid = run("docker", "inspect", "-f", "{{.State.Pid}}", require("SRC_CONTAINER", SRC_CONTAINER)).strip()
    if not src_pid.isdigit() or int(src_pid) <= 1:
        return False, "no-src-pid"
    expected_if = require("EXPECTED_IF", EXPECTED_IF)
    dst_ip = require("CANARY_PREFIX", CANARY_PREFIX).split("/", 1)[0]

    capture = subprocess.Popen(
        ["nsenter", "-t", src_pid, "-n", "timeout", "3", "tcpdump", "-i", "any", "-n", "-c", "3", f"host {dst_ip}"],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    time.sleep(0.3)
    subprocess.run(
        ["nsenter", "-t", src_pid, "-n", "ping", "-c", "3", "-i", "0.2", "-W", "1", dst_ip],
        text=True,
        capture_output=True,
        check=False,
    )
    out, _ = capture.communicate(timeout=5)
    for line in (out or "").splitlines():
        if f"{expected_if} Out" in line or f"{expected_if}:" in line:
            return True, "ok"
    return False, f"probe-not-on-{expected_if}: {out.strip()[-300:]}"


bring_fault_link_up()
reason = "timeout"
while time.time() < DEADLINE:
    link_a_ok, link_a_reason = link_state(require("FAULT_NODE_A", FAULT_NODE_A), require("FAULT_DEV_A", FAULT_DEV_A))
    link_b_ok, link_b_reason = link_state(require("FAULT_NODE_B", FAULT_NODE_B), require("FAULT_DEV_B", FAULT_DEV_B))
    if not (link_a_ok and link_b_ok):
        bring_fault_link_up()
        reason = f"link-not-up: a={link_a_reason} b={link_b_reason}"
        time.sleep(1)
        continue
    ok_route, reason = route_back()
    if not ok_route:
        time.sleep(1)
        continue
    ok_dp, dp_reason = dataplane_back()
    if not ok_dp:
        reason = dp_reason
        time.sleep(1)
        continue
    report_debug_event(
        "A",
        "[DEBUG] baseline restored",
        {
            "src_container": require("SRC_CONTAINER", SRC_CONTAINER),
            "canary_prefix": require("CANARY_PREFIX", CANARY_PREFIX),
            "expected_if": require("EXPECTED_IF", EXPECTED_IF),
            "fault_node_a": require("FAULT_NODE_A", FAULT_NODE_A),
            "fault_dev_a": require("FAULT_DEV_A", FAULT_DEV_A),
            "fault_node_b": require("FAULT_NODE_B", FAULT_NODE_B),
            "fault_dev_b": require("FAULT_DEV_B", FAULT_DEV_B),
        },
    )
    print("mesh baseline ready")
    raise SystemExit(0)

report_debug_event(
    "A",
    "[DEBUG] baseline restore timeout",
    {
        "reason": reason,
        "src_container": require("SRC_CONTAINER", SRC_CONTAINER),
        "canary_prefix": require("CANARY_PREFIX", CANARY_PREFIX),
        "expected_if": require("EXPECTED_IF", EXPECTED_IF),
    },
)
print("mesh baseline timeout", file=sys.stderr)
print(reason, file=sys.stderr)
raise SystemExit(1)
