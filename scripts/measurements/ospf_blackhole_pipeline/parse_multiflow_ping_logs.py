#!/usr/bin/env python3
from __future__ import annotations
import importlib.util
from pathlib import Path
import sys

TARGET = Path(__file__).resolve().parent.parent / 'stale_window' / 'kernel' / 'parse_multiflow_ping_logs.py'
SPEC = importlib.util.spec_from_file_location('_stale_kernel_parse_multiflow_ping_logs', TARGET)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError(f'failed to load {TARGET}')
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
for name in dir(MODULE):
    if name.startswith('__') and name not in {'__all__', '__doc__'}:
        continue
    globals()[name] = getattr(MODULE, name)

if __name__ == '__main__':
    raise SystemExit(MODULE.main())
