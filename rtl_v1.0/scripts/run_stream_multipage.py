#!/usr/bin/env python3
"""Generate, compile, and run the v0.8 multi-page streamed network."""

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
    RTL / "t_ran_output_to_x_bridge.v",
    RTL / "t_ran_sync_byte_reader.v",
    RTL / "t_ran_sync_byte_rom.v",
    RTL / "t_ran_valid_ready_watchdog.v",
    RTL / "tb_stream_multipage.v",
]
SIM = RESULTS / "stream_multipage.vvp"


def run(cmd, cwd=None):
    return subprocess.run(cmd, text=True, capture_output=True, cwd=cwd, check=False)


def main() -> int:
    gen = run([sys.executable, str(ROOT / "scripts" / "generate_stream_multipage.py")])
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

    mem_dir = (ROOT / "generated" / "stream_multipage").relative_to(ROOT).as_posix()
    sp = run(["vvp", str(SIM), f"+MEM_DIR={mem_dir}"], cwd=ROOT)
    output = (sp.stdout + sp.stderr).strip()
    print(output)

    passed = sp.returncode == 0 and "RESULT STREAM_MULTIPAGE_PASS" in output
    result = {"passed": passed, "mem_dir": mem_dir, "output": output}

    m1 = re.search(
        r"L1 cycles=(\d+) batches=(\d+) overlap=(\d+) writes=(\d+)", output
    )
    m2 = re.search(
        r"L2 cycles=(\d+) batches=(\d+) overlap=(\d+) writes=(\d+) "
        r"bridge_bytes=(\d+)",
        output,
    )
    if m1:
        result["layer1"] = {
            "cycles": int(m1.group(1)),
            "batches": int(m1.group(2)),
            "overlap_cycles": int(m1.group(3)),
            "output_writes": int(m1.group(4)),
        }
    if m2:
        result["layer2"] = {
            "cycles": int(m2.group(1)),
            "batches": int(m2.group(2)),
            "overlap_cycles": int(m2.group(3)),
            "output_writes": int(m2.group(4)),
            "bridge_bytes": int(m2.group(5)),
        }

    mb = re.search(
        r"BACKPRESSURE max_stall L1=(\d+) L2=(\d+) first_byte=(\d+)",
        output,
    )
    if mb:
        result["backpressure"] = {
            "max_stall_l1": int(mb.group(1)),
            "max_stall_l2": int(mb.group(2)),
            "first_byte_cycles": int(mb.group(3)),
        }

    (RESULTS / "stream_multipage_results.json").write_text(
        json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
