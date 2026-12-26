#!/usr/bin/env python3
"""Generate, compile, and run the v0.6 streamed full-layer test."""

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
    RTL / "t_ran_mac_core.v",
    RTL / "t_ran_byte_ram.v",
    RTL / "t_ran_stream_layer_engine.v",
    RTL / "tb_stream_layer.v",
]
SIM = RESULTS / "stream_layer.vvp"


def run(cmd, cwd=None):
    return subprocess.run(cmd, text=True, capture_output=True, cwd=cwd, check=False)


def main() -> int:
    gen = run([sys.executable, str(ROOT / "scripts" / "generate_stream_layer.py")])
    if gen.returncode != 0:
        print(gen.stdout)
        print(gen.stderr)
        return gen.returncode

    cp = run(["iverilog", "-g2012", "-Wall", "-o", str(SIM),
              *(str(p) for p in SOURCES)])
    if cp.returncode != 0:
        print(cp.stdout)
        print(cp.stderr)
        return cp.returncode

    mem_dir = (ROOT / "generated" / "stream_layer").relative_to(ROOT).as_posix()
    sp = run(["vvp", str(SIM), f"+MEM_DIR={mem_dir}"], cwd=ROOT)
    output = (sp.stdout + sp.stderr).strip()
    print(output)

    passed = sp.returncode == 0 and "RESULT STREAM_LAYER_PASS" in output
    match = re.search(
        r"cycles=(\d+)\s+groups=(\d+)\s+pages=(\d+)\s+batches=(\d+)\s+"
        r"completed=(\d+)\s+overlap=(\d+)\s+writes=(\d+)",
        output,
    )
    result = {
        "passed": passed,
        "mem_dir": mem_dir,
        "output": output,
    }
    if match:
        result.update({
            "cycles": int(match.group(1)),
            "groups": int(match.group(2)),
            "pages": int(match.group(3)),
            "batches": int(match.group(4)),
            "completed_batches": int(match.group(5)),
            "overlap_cycles": int(match.group(6)),
            "output_writes": int(match.group(7)),
        })

    (RESULTS / "stream_layer_results.json").write_text(
        json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
