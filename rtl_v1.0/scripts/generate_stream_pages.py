#!/usr/bin/env python3
"""Generate deterministic streamed X/W pages and signed MAC expectations."""

from __future__ import annotations

import json
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "generated" / "stream"
OUT.mkdir(parents=True, exist_ok=True)

SEED = 20261227
BATCHES = 3
IN_DIM = 32
OUT_DIM = 8
ACC_W = 24


def s8(value: int) -> int:
    value &= 0xFF
    return value - 256 if value >= 128 else value


def s24(value: int) -> int:
    value &= (1 << ACC_W) - 1
    return value - (1 << ACC_W) if value >= (1 << (ACC_W - 1)) else value


def main() -> int:
    rng = random.Random(SEED)
    stream: list[int] = []
    expected: list[list[int]] = []
    manifest_batches = []

    for b in range(BATCHES):
        x = [s8(rng.randint(-8, 8)) for _ in range(IN_DIM)]
        weights = [
            [s8(rng.randint(-4, 4)) for _ in range(IN_DIM)]
            for _ in range(OUT_DIM)
        ]
        outputs = []
        for k in range(OUT_DIM):
            outputs.append(sum(x[j] * weights[k][j] for j in range(IN_DIM)))

        stream.extend(x)
        for row in weights:
            stream.extend(row)
        expected.append(outputs)
        manifest_batches.append({
            "batch": b,
            "x": x,
            "weights": weights,
            "expected": outputs,
        })

    (OUT / "stream.hex").write_text(
        "\n".join(f"{s8(v) & 0xFF:02x}" for v in stream) + "\n",
        encoding="utf-8",
    )

    # One 24-bit hex lane per line.
    expected_lines = []
    for outputs in expected:
        for value in outputs:
            expected_lines.append(f"{s24(value) & ((1 << ACC_W) - 1):06x}")
    (OUT / "expected.hex").write_text("\n".join(expected_lines) + "\n", encoding="utf-8")

    manifest = {
        "seed": SEED,
        "batches": BATCHES,
        "in_dim": IN_DIM,
        "out_dim": OUT_DIM,
        "acc_w": ACC_W,
        "bytes_per_batch": IN_DIM + OUT_DIM * IN_DIM,
        "note": "Each batch is one 8x32 S8 page. No bias/activation in this timing integration test.",
        "batches_detail": manifest_batches,
    }
    (OUT / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    print(f"generated {BATCHES} batches, {len(stream)} stream bytes")
    print(f"expected lanes: {BATCHES * OUT_DIM}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
