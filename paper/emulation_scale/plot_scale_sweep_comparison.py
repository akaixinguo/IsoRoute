#!/usr/bin/env python3
from pathlib import Path
import runpy


SCRIPT = Path(__file__).resolve().parents[2] / "scripts/measurements/plot_scale_sweep_comparison.py"
runpy.run_path(str(SCRIPT), run_name="__main__")
