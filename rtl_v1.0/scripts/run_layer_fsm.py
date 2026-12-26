#!/usr/bin/env python3
"""Compile and run the full-layer FSM regression."""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl"
RESULTS = ROOT / "results"
RESULTS.mkdir(exist_ok=True)

SOURCES = [
    RTL / "t_ran_address_gen.v",
    RTL / "t_ran_byte_ram.v",
    RTL / "t_ran_mac_core.v",
    RTL / "t_ran_layer_engine.v",
    RTL / "tb_layer_engine.v",
]
SIM = RESULTS / "layer_fsm.vvp"


def run(cmd):
    return subprocess.run(cmd, text=True, capture_output=True, check=False)


def main() -> int:
    compile_cmd = [
        "iverilog", "-g2005", "-Wall", "-o", str(SIM),
        *(str(p) for p in SOURCES),
    ]
    cp = run(compile_cmd)
    if cp.returncode != 0:
        print(cp.stdout)
        print(cp.stderr)
        return cp.returncode

    sp = run(["vvp", str(SIM)])
    output = (sp.stdout + sp.stderr).strip()
    print(output)

    layers = []
    for m in re.finditer(
        r"LAYER DONE in=(\d+) out=(\d+) groups=(\d+) pages=(\d+) cycles=(\d+)",
        output,
    ):
        layers.append({
            "in_dim": int(m.group(1)),
            "out_dim": int(m.group(2)),
            "groups": int(m.group(3)),
            "pages": int(m.group(4)),
            "cycles": int(m.group(5)),
        })

    passed = sp.returncode == 0 and "RESULT LAYER_FSM_PASS" in output
    (RESULTS / "layer_fsm_results.json").write_text(
        json.dumps({"passed": passed, "layers": layers, "output": output},
                   ensure_ascii=False, indent=2),
        encoding="utf-8",
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
