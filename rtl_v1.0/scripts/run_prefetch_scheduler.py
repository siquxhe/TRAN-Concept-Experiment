#!/usr/bin/env python3
"""Compile and run the v0.4 double-buffer scheduler test."""

from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl"
RESULTS = ROOT / "results"
RESULTS.mkdir(exist_ok=True)

SOURCES = [
    RTL / "t_ran_prefetch_scheduler.v",
    RTL / "tb_prefetch_scheduler.v",
]
SIM = RESULTS / "prefetch_scheduler.vvp"


def main() -> int:
    cp = subprocess.run(
        ["iverilog", "-g2012", "-Wall", "-o", str(SIM),
         *(str(p) for p in SOURCES)],
        text=True, capture_output=True, check=False,
    )
    if cp.returncode != 0:
        print(cp.stdout)
        print(cp.stderr)
        return cp.returncode

    sp = subprocess.run(
        ["vvp", str(SIM)], text=True, capture_output=True, check=False
    )
    output = (sp.stdout + sp.stderr).strip()
    print(output)

    match = re.search(
        r"cycles=(\d+)\s+completed=(\d+)\s+compute_starts=(\d+)\s+"
        r"overlap_cycles=(\d+)",
        output,
    )
    result = {
        "passed": sp.returncode == 0 and "RESULT PREFETCH_SCHEDULER_PASS" in output,
        "output": output,
    }
    if match:
        result.update({
            "cycles": int(match.group(1)),
            "completed_batches": int(match.group(2)),
            "compute_starts": int(match.group(3)),
            "overlap_cycles": int(match.group(4)),
        })

    (RESULTS / "prefetch_scheduler_results.json").write_text(
        json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    return 0 if result["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
