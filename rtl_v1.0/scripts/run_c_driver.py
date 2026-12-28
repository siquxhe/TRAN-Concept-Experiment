#!/usr/bin/env python3
"""Build and run T-RAN C host-driver and DMA descriptor tests."""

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

MEM_DIR = ROOT / "generated" / "stream_multipage"
EXE_SUFFIX = ".exe" if os.name == "nt" else ""

TARGETS = [
    {
        "name": "driver",
        "exe": f"c_driver_test{EXE_SUFFIX}",
        "sources": [
            DRIVER_DIR / "t_ran_driver.c",
            DRIVER_DIR / "t_ran_ring.c",
            DRIVER_DIR / "test_t_ran_driver.c",
        ],
        "args": [str(MEM_DIR)],
        "pass_markers": [
            "C_DRIVER_TEST_PASS",
            "C_RING_TEST_PASS",
        ],
        "fail_markers": ["C_DRIVER_TEST_FAIL"],
    },
    {
        "name": "dma",
        "exe": f"c_dma_test{EXE_SUFFIX}",
        "sources": [
            DRIVER_DIR / "t_ran_dma.c",
            DRIVER_DIR / "test_t_ran_dma.c",
        ],
        "args": [],
        "pass_markers": ["C_DMA_TEST_PASS"],
        "fail_markers": ["C_DMA_TEST_FAIL"],
    },
    {
        "name": "sg",
        "exe": f"c_sg_test{EXE_SUFFIX}",
        "sources": [
            DRIVER_DIR / "t_ran_dma.c",
            DRIVER_DIR / "test_t_ran_sg.c",
        ],
        "args": [],
        "pass_markers": ["C_SG_TEST_PASS"],
        "fail_markers": ["C_SG_TEST_FAIL"],
    },
    {
        "name": "recovery",
        "exe": f"c_recovery_test{EXE_SUFFIX}",
        "sources": [
            DRIVER_DIR / "t_ran_dma.c",
            DRIVER_DIR / "test_t_ran_recovery.c",
        ],
        "args": [],
        "pass_markers": ["C_RECOVERY_TEST_PASS"],
        "fail_markers": ["C_RECOVERY_TEST_FAIL"],
    },
]


def display_path(path: Path | str) -> str:
    """Return a repository-relative path when possible for portable evidence."""
    p = Path(path)
    try:
        return p.relative_to(ROOT).as_posix()
    except ValueError:
        return str(p)


def run_target(cc: str, target: dict, compiler_version: str) -> dict:
    exe_path = RESULTS / target["exe"]
    compile_cmd = [
        cc,
        "-std=c11",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-I",
        str(DRIVER_DIR),
        *(str(p) for p in target["sources"]),
        "-o",
        str(exe_path),
    ]
    display_compile_cmd = [display_path(arg) for arg in compile_cmd]
    compile_result = subprocess.run(
        compile_cmd, text=True, capture_output=True, check=False
    )

    evidence = {
        "target": target["name"],
        "passed": False,
        "compiler": compiler_version,
        "compile_command": display_compile_cmd,
        "compile_return_code": compile_result.returncode,
        "compile_stdout": compile_result.stdout,
        "compile_stderr": compile_result.stderr,
        "run_command": [],
        "return_code": None,
        "output": compile_result.stdout + compile_result.stderr,
    }

    if compile_result.returncode != 0:
        return evidence

    run_cmd = [str(exe_path), *target["args"]]
    display_run_cmd = [display_path(arg) for arg in run_cmd]
    run_result = subprocess.run(
        run_cmd,
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=False,
    )
    output = run_result.stdout + run_result.stderr
    evidence.update(
        {
            "run_command": display_run_cmd,
            "return_code": run_result.returncode,
            "output": output,
        }
    )

    passed = run_result.returncode == 0 and all(
        marker in output for marker in target["pass_markers"]
    ) and not any(marker in output for marker in target["fail_markers"])
    evidence["passed"] = passed
    return evidence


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

    target_results = []
    combined_output = []
    all_passed = True

    for target in TARGETS:
        result = run_target(cc, target, compiler_version)
        target_results.append(result)
        combined_output.append(result["output"])
        print(result["output"], end="")
        all_passed = all_passed and result["passed"]

    payload = {
        "version": "v1.2.5",
        "passed": all_passed,
        "compiler": compiler_version,
        "output": "\n".join(combined_output),
        "driver": target_results[0],
        "dma": target_results[1],
        "sg": target_results[2],
        "recovery": target_results[3],
        "coverage": [
            "wrong CRC recovery",
            "bias1/bias2/W2 session load",
            "poll completion",
            "IRQ completion",
            "16-byte output comparison",
            "byte-ring wrap and bulk consume",
            "slow-consumer ring full and resume",
            "DMA descriptor ownership and completion ordering",
            "DMA ring wrap, reclaim, backpressure, and source timeout resume",
            "scatter-gather chain linkage, noncontiguous buffers, wrap, validation, timeout resume, and segment error stop",
            "software chain recovery after source error or host abort, partial-segment remainder retry, canceled unstarted segments, and invalid recovery state rejection",
        ],
        "boundary": (
            "Host-side mock backend, software byte ring, simulated DMA "
            "descriptor ring, software scatter-gather chain model, and "
            "software recovery policy only; not a VPI, AXI-Lite, "
            "AXI-Stream, real DMA controller, hardware scatter-gather engine, "
            "hardware abort/reset, cache-coherent Linux DMA, UART, or Linux "
            "IRQ backend test."
        ),
    }

    (RESULTS / "c_driver_results.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    if all_passed:
        print("ALL_C_DRIVER_CHECKS_PASS")
        return 0

    print("C_DRIVER_TEST_FAILED")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
