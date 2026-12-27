#!/usr/bin/env python3
"""Generate, compile, and run the v1.0 closed-loop release test."""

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
    RTL / "t_ran_sync_byte_reader.v",
    RTL / "t_ran_sync_byte_rom.v",
    RTL / "t_ran_sync_weight_ram.v",
    RTL / "t_ran_load_session.v",
    RTL / "t_ran_output_to_x_bridge.v",
    RTL / "t_ran_valid_ready_watchdog.v",
    RTL / "t_ran_output_streamer.v",
    RTL / "t_ran_accelerator.v",
    RTL / "tb_release_closed_loop.v",
]
SIM = RESULTS / "release_closed_loop.vvp"


def run(cmd, cwd=None):
    return subprocess.run(cmd, text=True, capture_output=True, cwd=cwd, check=False)


def main() -> int:
    gen = run([sys.executable, str(ROOT / "scripts" / "generate_stream_multipage.py")])
    if gen.returncode != 0:
        print(gen.stdout)
        print(gen.stderr)
        return gen.returncode

    desc = run([sys.executable, str(ROOT / "scripts" / "generate_layer_descriptor.py")])
    if desc.returncode != 0:
        print(desc.stdout)
        print(desc.stderr)
        return desc.returncode

    cp = run([
        "iverilog", "-g2012", "-Wall", "-I", str(RTL), "-o", str(SIM),
        *(str(p) for p in SOURCES),
    ])
    if cp.returncode != 0:
        print(cp.stdout)
        print(cp.stderr)
        return cp.returncode

    mem_dir = (ROOT / "generated" / "stream_multipage").relative_to(ROOT).as_posix()
    sp = run(["vvp", str(SIM), f"+MEM_DIR={mem_dir}"], cwd=ROOT)
    output = (sp.stdout + sp.stderr).strip()
    print(output)

    passed = sp.returncode == 0 and "RESULT RELEASE_CLOSED_LOOP_PASS" in output
    result = {"passed": passed, "mem_dir": mem_dir, "output": output}

    m = re.search(
        r"RELEASE cycles=(\d+) in=(\d+) out=(\d+) bridge=(\d+) stall=(\d+)/(\d+)",
        output,
    )
    if m:
        result.update({
            "cycles": int(m.group(1)),
            "bytes_in": int(m.group(2)),
            "bytes_out": int(m.group(3)),
            "bridge_bytes": int(m.group(4)),
            "max_stall_l1": int(m.group(5)),
            "max_stall_l2": int(m.group(6)),
        })

    (RESULTS / "release_closed_loop_results.json").write_text(
        json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
