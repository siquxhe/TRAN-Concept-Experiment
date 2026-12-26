#!/usr/bin/env python3
"""Run the T-RAN MAC RTL matrix with Icarus Verilog.

This is a functional/cycle experiment. It does not estimate Minecraft ticks,
redstone block count, synthesis area, or maximum frequency.
"""

from __future__ import annotations

import csv
import json
import math
import re
import subprocess
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import List

ROOT = Path(__file__).resolve().parents[1]
RTL_DIR = ROOT / "rtl"
RESULTS_DIR = ROOT / "results"
RESULTS_DIR.mkdir(exist_ok=True)

DUT = RTL_DIR / "t_ran_mac_core.v"
TB = RTL_DIR / "tb_mac_core.v"

# arch, name, compute cycles/page, physical multipliers, weight bytes/cycle
ARCHS = [
    (0, "P256", 1, 256, 256),
    (1, "S8", 32, 8, 8),
    (2, "S1", 256, 1, 1),
]
ACC_WIDTHS = [16, 20, 24]
OVERFLOWS = [
    (1, "saturate"),
    (0, "wrap"),
]

# Full 512->512 layer: 64 groups * 16 pages = 1024 group-page batches.
BATCHES_PER_LAYER = 1024
LAYERS = 3
TOTAL_BATCHES = BATCHES_PER_LAYER * LAYERS
WEIGHT_BYTES_PER_BATCH = 8 * 32


@dataclass
class CaseResult:
    arch: int
    arch_name: str
    acc_width: int
    overflow: str
    pass_: bool
    measured_cycles: int
    expected_cycles: int
    compile_returncode: int
    sim_returncode: int
    output: str


def run_command(cmd: List[str]) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd,
        text=True,
        capture_output=True,
        check=False,
    )


def main() -> int:
    rows: List[CaseResult] = []

    for arch, name, compute_cycles, multipliers, bus_bytes in ARCHS:
        load_cycles = math.ceil(WEIGHT_BYTES_PER_BATCH / bus_bytes)
        overlap_page_cycles = max(compute_cycles, load_cycles)
        sequential_page_cycles = compute_cycles + load_cycles

        for acc_width in ACC_WIDTHS:
            for sat_value, overflow_name in OVERFLOWS:
                sim_file = RESULTS_DIR / (
                    f"sim_{name}_{acc_width}_{overflow_name}.vvp"
                )
                compile_cmd = [
                    "iverilog",
                    "-g2005",
                    "-o",
                    str(sim_file),
                    f"-DT_RAN_ARCH={arch}",
                    f"-DT_RAN_ACC_W={acc_width}",
                    f"-DT_RAN_SATURATE={sat_value}",
                    str(DUT),
                    str(TB),
                ]
                compile_proc = run_command(compile_cmd)
                if compile_proc.returncode != 0:
                    print(compile_proc.stdout)
                    print(compile_proc.stderr)
                    raise SystemExit(
                        f"compile failed: {name}/{acc_width}/{overflow_name}"
                    )

                sim_proc = run_command(["vvp", str(sim_file)])
                output = (sim_proc.stdout + sim_proc.stderr).strip()
                match = re.search(
                    r"RESULT (PASS|FAIL).*cycles=(\d+)", output
                )
                passed = (
                    sim_proc.returncode == 0
                    and match is not None
                    and match.group(1) == "PASS"
                )
                measured = int(match.group(2)) if match else -1

                expected = compute_cycles
                row = CaseResult(
                    arch=arch,
                    arch_name=name,
                    acc_width=acc_width,
                    overflow=overflow_name,
                    pass_=passed,
                    measured_cycles=measured,
                    expected_cycles=expected,
                    compile_returncode=compile_proc.returncode,
                    sim_returncode=sim_proc.returncode,
                    output=output,
                )
                rows.append(row)
                print(
                    f"{name:4s} acc={acc_width:2d} {overflow_name:8s} "
                    f"{'PASS' if passed else 'FAIL'} cycles={measured}"
                )

                if not passed:
                    print(output)
                    raise SystemExit(1)

    resource_rows = []
    for arch, name, compute_cycles, multipliers, bus_bytes in ARCHS:
        load_cycles = math.ceil(WEIGHT_BYTES_PER_BATCH / bus_bytes)
        resource_rows.append({
            "arch": name,
            "compute_cycles_per_page": compute_cycles,
            "weight_bus_bytes_per_cycle": bus_bytes,
            "weight_load_cycles_per_page": load_cycles,
            "overlap_page_cycles": max(compute_cycles, load_cycles),
            "sequential_page_cycles": compute_cycles + load_cycles,
            "multipliers": multipliers,
            "accumulator_flipflops_24bit": 8 * 24,
            "full_3layer_compute_cycles": TOTAL_BATCHES * compute_cycles,
            "full_3layer_overlap_load_cycles": (
                TOTAL_BATCHES * max(compute_cycles, load_cycles)
            ),
            "full_3layer_sequential_load_cycles": (
                TOTAL_BATCHES * (compute_cycles + load_cycles)
            ),
        })

    json_path = RESULTS_DIR / "rtl_matrix.json"
    csv_path = RESULTS_DIR / "rtl_matrix.csv"
    summary_path = RESULTS_DIR / "resource_model.json"

    json_path.write_text(
        json.dumps(
            {
                "total_batches": TOTAL_BATCHES,
                "weight_bytes_per_batch": WEIGHT_BYTES_PER_BATCH,
                "cases": [asdict(r) for r in rows],
                "resource_model": resource_rows,
            },
            ensure_ascii=False,
            indent=2,
        ),
        encoding="utf-8",
    )

    with csv_path.open("w", newline="", encoding="utf-8-sig") as f:
        writer = csv.DictWriter(f, fieldnames=list(asdict(rows[0]).keys()))
        writer.writeheader()
        for row in rows:
            writer.writerow(asdict(row))

    summary_path.write_text(
        json.dumps(resource_rows, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    print(f"\nWrote {json_path}")
    print(f"Wrote {csv_path}")
    print(f"Wrote {summary_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
