#!/usr/bin/env python3
"""Run all T-RAN v1.0 functional regressions, models, and coarse synthesis."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"

STEPS = [
    "run_rtl_matrix.py",
    "run_layer_fsm.py",
    "run_v03_operators.py",
    "run_e2e_network.py",
    "run_prefetch_scheduler.py",
    "run_stream_pipeline.py",
    "run_stream_layer.py",
    "run_stream_network.py",
    "run_stream_multipage.py",
    "run_release.py",
    "run_v11_hardening.py",
    "run_v12_host.py",
    "run_c_driver.py",
    "prefetch_model.py",
    "run_yosys.py",
]


def main() -> int:
    for name in STEPS:
        print(f"\n=== {name} ===")
        cp = subprocess.run([sys.executable, str(SCRIPTS / name)], check=False)
        if cp.returncode != 0:
            print(f"FAILED: {name}")
            return cp.returncode
    print("\nALL_V10_CHECKS_PASS")
    print("ALL_V11_HARDENING_CHECKS_PASS")
    print("ALL_V12_HOST_CHECKS_PASS")
    print("ALL_C_DRIVER_CHECKS_PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
