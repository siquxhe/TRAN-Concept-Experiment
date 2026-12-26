#!/usr/bin/env python3
"""Generate, compile, and run the streaming double-buffer page test."""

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
    RTL / "t_ran_stream_page_engine.v",
    RTL / "tb_stream_pipeline.v",
]
SIM = RESULTS / "stream_pipeline.vvp"


def run(cmd, cwd=None):
    return subprocess.run(cmd, text=True, capture_output=True, cwd=cwd, check=False)


def main() -> int:
    gen = run([sys.executable, str(ROOT / "scripts" / "generate_stream_pages.py")])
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

    mem_dir = (ROOT / "generated" / "stream").relative_to(ROOT).as_posix()
    sp = run(["vvp", str(SIM), f"+MEM_DIR={mem_dir}"], cwd=ROOT)
    output = (sp.stdout + sp.stderr).strip()
    print(output)

    passed = sp.returncode == 0 and "RESULT STREAM_PIPELINE_PASS" in output
    match = re.search(
        r"cycles=(\d+)\s+completed=(\d+)\s+received=(\d+)\s+overlap=(\d+)",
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
            "completed_batches": int(match.group(2)),
            "received_batches": int(match.group(3)),
            "overlap_cycles": int(match.group(4)),
        })

    (RESULTS / "stream_pipeline_results.json").write_text(
        json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
