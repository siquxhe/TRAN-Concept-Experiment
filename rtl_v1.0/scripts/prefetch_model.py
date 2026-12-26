#!/usr/bin/env python3
"""Cycle-level prefetch/overlap model for the inferred T-RAN S8 engine.

This is not a gate-level timing model.  It uses the v0.2 measured fixed-page
load shape and explicitly separates:
  X: 32 input bytes/page
  W: 256 weight bytes/group-page
  M: 32 S8 MAC cycles
  P: FSM finalize/write/next/start overhead

The default P=20 is calibrated only from the 8->8 one-group/page run
(340 = 32 + 256 + 32 + 20).  Real full-layer overhead may differ because of
page boundaries, group boundaries, RAM arbitration, and external loading.
"""

from __future__ import annotations

import csv
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESULTS = ROOT / "results"
RESULTS.mkdir(exist_ok=True)

X = 32
W = 256
M = 32
P = 20

BATCHES_FULL = 1024  # 64 groups * 16 pages for 512->512
LAYER_COUNT = 3


def serial_latency(batches: int) -> int:
    """Current v0.2-like schedule: X then W then MAC then post-processing."""
    return batches * (X + W + M + P)


def parallel_xw_latency(batches: int) -> int:
    """Input and weight RAM are separate, so X and W can load concurrently."""
    return batches * (max(X, W) + M + P)


def software_pipelined_throughput(batches: int) -> dict[str, int]:
    """Double-buffered next W/X overlaps current MAC and post-processing.

    Steady-state throughput is bounded by the longest per-batch resource.
    The first batch pays X+W+M+P; the last batch pays finalize/write tail.
    """
    steady = max(X, W, M + P)
    prologue = X + W + M + P
    tail = P
    total = prologue + max(0, batches - 1) * steady + tail
    return {
        "steady_cycles_per_batch": steady,
        "prologue": prologue,
        "tail": tail,
        "total": total,
    }


def main() -> int:
    rows = []
    for name, batches in [("single_page", 1), ("full_512_layer", BATCHES_FULL)]:
        serial = serial_latency(batches)
        parallel = parallel_xw_latency(batches)
        pipelined = software_pipelined_throughput(batches)
        rows.append({
            "workload": name,
            "batches": batches,
            "serial_cycles": serial,
            "parallel_input_weight_cycles": parallel,
            "parallel_improvement_pct": round(100 * (serial - parallel) / serial, 2),
            "double_buffer_total_cycles": pipelined["total"],
            "double_buffer_steady_per_batch": pipelined["steady_cycles_per_batch"],
            "double_buffer_improvement_pct": round(
                100 * (serial - pipelined["total"]) / serial, 2
            ),
        })

    full_three = {
        "serial_three_layers": serial_latency(BATCHES_FULL) * LAYER_COUNT,
        "parallel_xw_three_layers": parallel_xw_latency(BATCHES_FULL) * LAYER_COUNT,
        "double_buffer_three_layers":
            software_pipelined_throughput(BATCHES_FULL)["total"] * LAYER_COUNT,
    }

    payload = {
        "assumptions": {
            "X_bytes_per_page": X,
            "W_bytes_per_group_page": W,
            "S8_mac_cycles": M,
            "fixed_fsm_overhead_cycles": P,
            "note": "Calibrated to small v0.2 regressions; not a full-network or "
                    "Minecraft-tick measurement. Weight bandwidth remains the "
                    "dominant bound unless weights are reused, widened, or "
                    "cached across pages/groups.",
        },
        "rows": rows,
        "three_full_layers": full_three,
    }

    (RESULTS / "prefetch_model.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    with (RESULTS / "prefetch_model.csv").open("w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0].keys()))
        writer.writeheader()
        writer.writerows(rows)

    print(json.dumps(payload, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
