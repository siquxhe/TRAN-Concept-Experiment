#!/usr/bin/env python3
"""Generate, compile, and run the end-to-end quantized network test."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl"
RESULTS = ROOT / "results"
GEN = ROOT / "generated" / "e2e"
RESULTS.mkdir(exist_ok=True)

SOURCES = [
    RTL / "t_ran_address_gen.v",
    RTL / "t_ran_byte_ram.v",
    RTL / "t_ran_mac_core.v",
    RTL / "t_ran_layer_engine.v",
    RTL / "tb_e2e_network.v",
]
SIM = RESULTS / "e2e_network.vvp"


def run(cmd, cwd=None):
    return subprocess.run(cmd, text=True, capture_output=True, cwd=cwd,
                          check=False)


def main() -> int:
    gen = run([sys.executable, str(ROOT / "scripts" / "generate_e2e_network.py")])
    if gen.returncode != 0:
        print(gen.stdout)
        print(gen.stderr)
        return gen.returncode

    cp = run(["iverilog", "-g2005", "-Wall", "-o", str(SIM),
             *(str(p) for p in SOURCES)])
    if cp.returncode != 0:
        print(cp.stdout)
        print(cp.stderr)
        return cp.returncode

    mem_dir = GEN.relative_to(ROOT).as_posix()
    sp = run(["vvp", str(SIM), f"+MEM_DIR={mem_dir}"], cwd=ROOT)
    output = (sp.stdout + sp.stderr).strip()
    print(output)

    passed = sp.returncode == 0 and "RESULT E2E_NETWORK_PASS" in output
    (RESULTS / "e2e_network_results.json").write_text(
        json.dumps({"passed": passed, "mem_dir": mem_dir, "output": output},
                   ensure_ascii=False, indent=2),
        encoding="utf-8",
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
