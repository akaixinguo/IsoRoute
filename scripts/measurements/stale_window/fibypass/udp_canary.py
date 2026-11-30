#!/usr/bin/env python3
from pathlib import Path
import os
import sys

SCRIPT_DIR = Path(__file__).resolve().parent
os.execv(sys.executable, [sys.executable, str(SCRIPT_DIR / "../share/udp_canary.py"), *sys.argv[1:]])
