#!/usr/bin/env python3
"""Run bounded generic Yosys synthesis for small v0.3 operator blocks.

The full layer engine is intentionally not synthesized here: it contains
multi-Mbit inferred RAMs and the earlier unbounded generic run did not finish.
This script gives a reproducible small-block result, not a target-device
area/frequency estimate.
"""

from __future__ import annotations

import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl"
RESULTS = ROOT / "results"
SYNTH = RESULTS / "synthesis"
SYNTH.mkdir(parents=True, exist_ok=True)

JOBS = [
    {
        "name": "requant",
        "top": "t_ran_requant",
        "files": ["t_ran_requant.v"],
        "params": {},
    },
    {
        "name": "softmax8",
        "top": "t_ran_softmax8",
        "files": ["t_ran_softmax8.v"],
        "params": {},
    },
    {
        "name": "prac_eval",
        "top": "t_ran_prac_eval",
        "files": ["t_ran_prac_eval.v"],
        "params": {"TERMS": 2, "COEF_W": 32, "X_W": 32, "ACC_W": 64, "OUT_W": 32},
    },
    {
        "name": "mac_s1_acc24",
        "top": "t_ran_mac_core",
        "files": ["t_ran_mac_core.v"],
        "params": {"ARCH": 2, "ACC_W": 24, "SATURATE": 1},
    },
    {
        "name": "prefetch_scheduler",
        "top": "t_ran_prefetch_scheduler",
        "files": ["t_ran_prefetch_scheduler.v"],
        "params": {"BATCH_W": 16},
    },
    {
        "name": "output_x_bridge",
        "top": "t_ran_output_to_x_bridge",
        "files": ["t_ran_output_to_x_bridge.v"],
        "params": {
            "VALID_X": 40,
            "PAGE_SIZE": 32,
            "PAGE_COUNT": 2,
            "W_BYTES": 256,
            "BATCH_COUNT": 4,
            "ADDR_W": 10,
            "COUNT_W": 16,
            "READ_LATENCY": 1,
        },
    },
    {
        "name": "sync_byte_reader",
        "top": "t_ran_sync_byte_reader",
        "files": ["t_ran_sync_byte_reader.v"],
        "params": {"DATA_W": 8},
    },
    {
        "name": "sync_byte_rom",
        "top": "t_ran_sync_byte_rom",
        "files": ["t_ran_sync_byte_rom.v"],
        "params": {"WIDTH": 1024, "ADDR_W": 10},
    },
    {
        "name": "valid_ready_watchdog",
        "top": "t_ran_valid_ready_watchdog",
        "files": ["t_ran_valid_ready_watchdog.v"],
        "params": {"TIMEOUT_CYCLES": 16384, "COUNT_W": 16},
    },
    {
        "name": "output_streamer",
        "top": "t_ran_output_streamer",
        "files": ["t_ran_output_streamer.v"],
        "params": {"ADDR_W": 10, "COUNT_W": 16},
    },
    {
        "name": "load_session",
        "top": "t_ran_load_session",
        "files": ["t_ran_load_session.v"],
        "params": {"COUNT_W": 16, "ADDR_W": 16, "CRC_W": 32},
    },
    {
        "name": "external_byte_source",
        "top": "t_ran_external_byte_source",
        "files": ["t_ran_external_byte_source.v"],
        "params": {"WIDTH": 2880, "ADDR_W": 12, "COUNT_W": 16},
    },
    {
        "name": "sync_weight_ram",
        "top": "t_ran_sync_weight_ram",
        "files": ["t_ran_sync_weight_ram.v"],
        "params": {"WIDTH": 1024, "ADDR_W": 10},
    },
    # t_ran_stream_page_engine is intentionally excluded from this bounded
    # generic run: its two asynchronous byte arrays are expanded into large
    # register/read-mux networks and the 180s coarse run did not finish.
    # A target-specific implementation should use synchronous block RAM and
    # explicit read pipelines before area/timing synthesis.
]


def parse_stat(log: str) -> dict:
    def num(pattern: str) -> int | None:
        m = re.search(pattern, log, re.MULTILINE)
        return int(m.group(1)) if m else None

    return {
        "cells": num(r"^\s*(\d+)\s+cells\b"),
        "wire_bits": num(r"^\s*(\d+)\s+wire bits\b"),
        "public_wire_bits": num(r"^\s*(\d+)\s+public wire bits\b"),
        "memories": num(r"Number of memories:\s*(\d+)"),
        "memory_bits": num(r"Number of memory bits:\s*(\d+)"),
    }


def run_job(job: dict) -> dict:
    script_path = SYNTH / f"{job['name']}.ys"
    log_path = SYNTH / f"{job['name']}.log"
    lines = ["# Auto-generated bounded generic synthesis script"]
    for f in job["files"]:
        lines.append(f"read_verilog -sv {RTL / f}")
    for k, v in job["params"].items():
        lines.append(f"chparam -set {k} {v} {job['top']}")
    # Stop before ABC technology mapping: without a target library the ABC
    # run is slow and its result is not a meaningful area/frequency estimate.
    lines.append(f"synth -top {job['top']} -run coarse")
    lines.append("stat")
    script_path.write_text("\n".join(lines) + "\n", encoding="utf-8")

    try:
        cp = subprocess.run(
            ["yosys", "-s", str(script_path)],
            text=True,
            capture_output=True,
            stdin=subprocess.DEVNULL,
            timeout=180,
            check=False,
        )
        log = cp.stdout + cp.stderr
        status = "pass" if cp.returncode == 0 else "fail"
    except subprocess.TimeoutExpired as exc:
        log = (exc.stdout or "") + (exc.stderr or "") + "\nTIMEOUT_180S"
        status = "timeout"

    log_path.write_text(log, encoding="utf-8")
    return {
        "name": job["name"],
        "top": job["top"],
        "status": status,
        "log": str(log_path),
        **parse_stat(log),
    }


def main() -> int:
    results = [run_job(job) for job in JOBS]
    payload = {
        "note": "Generic Yosys synthesis only; no target library, timing, "
                "frequency, or redstone-element count is inferred.",
        "jobs": results,
    }
    (RESULTS / "synthesis_summary.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    for r in results:
        print(json.dumps(r, ensure_ascii=False))
    return 0 if all(r["status"] == "pass" for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
