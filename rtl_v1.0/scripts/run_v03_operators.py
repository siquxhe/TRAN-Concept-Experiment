#!/usr/bin/env python3
"""Compile and run v0.3 operator regression."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl"
RESULTS = ROOT / "results"
RESULTS.mkdir(exist_ok=True)

SOURCES = [
    RTL / "t_ran_requant.v",
    RTL / "t_ran_softmax8.v",
    RTL / "t_ran_prac_eval.v",
    RTL / "tb_v03_operators.v",
]
SIM = RESULTS / "v03_operators.vvp"


def run(cmd):
    return subprocess.run(cmd, text=True, capture_output=True, check=False)


def main() -> int:
    cp = run(["iverilog", "-g2005", "-Wall", "-o", str(SIM),
             *(str(p) for p in SOURCES)])
    if cp.returncode != 0:
        print(cp.stdout)
        print(cp.stderr)
        return cp.returncode

    sp = run(["vvp", str(SIM)])
    output = (sp.stdout + sp.stderr).strip()
    print(output)
    passed = sp.returncode == 0 and "RESULT V03_OPERATORS_PASS" in output
    (RESULTS / "v03_operators_results.json").write_text(
        json.dumps({"passed": passed, "output": output}, ensure_ascii=False,
                   indent=2),
        encoding="utf-8",
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
