#!/usr/bin/env python3
"""Build and run the transport-independent T-RAN C driver unit test."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DRIVER_DIR = ROOT / "drivers" / "c"
RESULTS = ROOT / "results"
RESULTS.mkdir(exist_ok=True)

SOURCES = [
    DRIVER_DIR / "t_ran_driver.c",
    DRIVER_DIR / "t_ran_ring.c",
    DRIVER_DIR / "test_t_ran_driver.c",
]
MEM_DIR = ROOT / "generated" / "stream_multipage"
EXE_NAME = "c_driver_test.exe" if os.name == "nt" else "c_driver_test"
EXE = RESULTS / EXE_NAME


def display_path(path: Path | str) -> str:
    """Return a repository-relative path when possible for portable evidence."""
    p = Path(path)
    try:
        return p.relative_to(ROOT).as_posix()
    except ValueError:
        return str(p)


def main() -> int:
    cc = os.environ.get("CC") or shutil.which("gcc") or shutil.which("cc")
    if cc is None:
        print("C_DRIVER_SKIP: no C compiler found")
        return 0

    version = subprocess.run(
        [cc, "--version"], text=True, capture_output=True, check=False
    )
    compiler_version = (version.stdout or version.stderr).splitlines()[0] \
        if (version.stdout or version.stderr) else ""

    compile_cmd = [
        cc,
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-I",
        str(DRIVER_DIR),
        *(str(p) for p in SOURCES),
        "-o",
        str(EXE),
    ]
    display_compile_cmd = [display_path(arg) for arg in compile_cmd]
    compile_result = subprocess.run(
        compile_cmd, text=True, capture_output=True, check=False
    )
    if compile_result.returncode != 0:
        print(compile_result.stdout)
        print(compile_result.stderr)
        payload = {
            "passed": False,
            "compiler": compiler_version,
            "compile_command": display_compile_cmd,
            "compile_stdout": compile_result.stdout,
            "compile_stderr": compile_result.stderr,
            "return_code": compile_result.returncode,
        }
        (RESULTS / "c_driver_results.json").write_text(
            json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        return compile_result.returncode

    run_cmd = [str(EXE), str(MEM_DIR)]
    display_run_cmd = [display_path(arg) for arg in run_cmd]
    run_result = subprocess.run(
        run_cmd,
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    output = run_result.stdout + run_result.stderr
    print(output)

    passed = (
        run_result.returncode == 0
        and "C_DRIVER_TEST_PASS" in run_result.stdout
        and "C_RING_TEST_PASS" in run_result.stdout
        and "C_DRIVER_TEST_FAIL" not in run_result.stdout
    )

    payload = {
        "version": "v1.2.2",
        "passed": passed,
        "compiler": compiler_version,
        "compile_command": display_compile_cmd,
        "run_command": display_run_cmd,
        "return_code": run_result.returncode,
        "output": output,
        "mem_dir": MEM_DIR.relative_to(ROOT).as_posix(),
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
        json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    if passed:
        print("ALL_C_DRIVER_CHECKS_PASS")
        return 0
    print("C_DRIVER_TEST_FAILED")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
