#!/usr/bin/env python3
"""Build and run the T-RAN C99 host-driver test with generated vectors."""
from __future__ import annotations

import json
import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RESULTS = ROOT / "results"
MEM_DIR = ROOT / "generated" / "stream_multipage"
EXE_NAME = "c_driver_test.exe" if os.name == "nt" else "c_driver_test"
EXE = RESULTS / EXE_NAME


def main() -> int:
    gcc = shutil.which("gcc")
    if gcc is None:
        print("ERROR: gcc is required for C driver test")
        return 2

    RESULTS.mkdir(parents=True, exist_ok=True)
    cmd = [
        gcc,
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-I", str(ROOT / "drivers" / "c"),
        str(ROOT / "drivers" / "c" / "t_ran_driver.c"),
        str(ROOT / "drivers" / "c" / "t_ran_ring.c"),
        str(ROOT / "drivers" / "c" / "test_t_ran_driver.c"),
        "-o", str(EXE),
    ]
    build = subprocess.run(cmd, cwd=ROOT, text=True, capture_output=True)
    if build.returncode != 0:
        print(build.stdout)
        print(build.stderr, file=sys.stderr)
        return build.returncode

    run_cmd = [str(EXE), str(MEM_DIR)]
    run = subprocess.run(run_cmd, cwd=ROOT, text=True, capture_output=True)
    output = run.stdout + run.stderr
    print(output, end="")
    if run.returncode != 0:
        return run.returncode

    checks = (
        "C_DRIVER_TEST_PASS" in output
        and "C_RING_TEST_PASS" in output
        and "ALL_C_DRIVER_CHECKS_PASS" in output
    )
    evidence = {
        "version": "v1.2.2",
        "passed": bool(checks),
        "compiler": subprocess.run(
            [gcc, "--version"], cwd=ROOT, text=True,
            capture_output=True, check=False
        ).stdout.splitlines()[0] if gcc else "unknown",
        "compile_command": cmd,
        "run_command": run_cmd,
        "return_code": run.returncode,
        "output": output,
        "mem_dir": str(MEM_DIR.relative_to(ROOT)),
        "coverage": [
            "wrong CRC recovery",
            "bias1/bias2/W2 session load",
            "poll completion",
            "IRQ completion",
            "16-byte output comparison",
            "byte-ring wrap and bulk consume",
            "slow-consumer ring full and resume",
        ],
        "boundary": (
            "Host-side mock backend and software byte ring only; not a VPI, "
            "AXI-Lite, AXI-Stream, DMA descriptor/scatter-gather, UART, or "
            "Linux IRQ backend test."
        ),
    }
    (RESULTS / "c_driver_results.json").write_text(
        json.dumps(evidence, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    return 0 if checks else 1


if __name__ == "__main__":
    raise SystemExit(main())
