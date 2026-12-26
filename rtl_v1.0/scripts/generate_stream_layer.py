#!/usr/bin/env python3
"""Generate a streamed multi-page/multi-group quantized layer.

The byte stream is ordered as (output group, input page):
  X[32 padded] followed by W[8][32 padded].
"""

from __future__ import annotations

import json
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "generated" / "stream_layer"
OUT.mkdir(parents=True, exist_ok=True)

SEED = 20261228
IN_DIM = 40
OUT_DIM = 16
PAGE_SIZE = 32
GROUP_SIZE = 8
SCALE = 128
SHIFT = 8
BIAS_OFFSET = 64


def s8(value: int) -> int:
    value &= 0xFF
    return value - 256 if value >= 128 else value


def quant_relu(sum_value: int, bias: int) -> int:
    value = sum_value + bias
    if value < 0:
        return 0
    # ReLU output is nonnegative, so half-up rounding is unambiguous.
    rounded = (value * SCALE + (1 << (SHIFT - 1))) >> SHIFT
    return max(-128, min(127, rounded))


def main() -> int:
    rng = random.Random(SEED)
    x = [rng.randint(-4, 4) for _ in range(IN_DIM)]
    weights = [
        [rng.randint(-2, 2) for _ in range(IN_DIM)]
        for _ in range(OUT_DIM)
    ]
    bias = [rng.randint(-2, 2) for _ in range(OUT_DIM)]

    page_count = (IN_DIM + PAGE_SIZE - 1) // PAGE_SIZE
    group_count = (OUT_DIM + GROUP_SIZE - 1) // GROUP_SIZE

    stream: list[int] = []
    expected: list[int] = []

    for group in range(group_count):
        for page in range(page_count):
            x_page = [0] * PAGE_SIZE
            for j in range(PAGE_SIZE):
                idx = page * PAGE_SIZE + j
                if idx < IN_DIM:
                    x_page[j] = x[idx]

            for k in range(GROUP_SIZE):
                out_idx = group * GROUP_SIZE + k
                for j in range(PAGE_SIZE):
                    idx = page * PAGE_SIZE + j
                    if out_idx < OUT_DIM and idx < IN_DIM:
                        stream.append(s8(weights[out_idx][idx]))
                    else:
                        stream.append(0)

            # X is sent first, then the W page.  The W loop above appends
            # row-major bytes; insert X before all W bytes for this batch.
            w_start = len(stream) - GROUP_SIZE * PAGE_SIZE
            stream[w_start:w_start] = [s8(v) for v in x_page]

    for n in range(OUT_DIM):
        total = sum(x[j] * weights[n][j] for j in range(IN_DIM))
        expected.append(quant_relu(total, bias[n]))

    # Bias image: offset 64, 16 valid bytes, then zero padding for tail lanes.
    bias_image = bias + [0] * (GROUP_SIZE * group_count - len(bias))
    bias_image += [0] * 16

    (OUT / "stream.hex").write_text(
        "\n".join(f"{s8(v) & 0xFF:02x}" for v in stream) + "\n",
        encoding="utf-8",
    )
    (OUT / "expected.hex").write_text(
        "\n".join(f"{v & 0xFF:02x}" for v in expected) + "\n",
        encoding="utf-8",
    )
    (OUT / "bias.hex").write_text(
        "\n".join(f"{s8(v) & 0xFF:02x}" for v in bias_image) + "\n",
        encoding="utf-8",
    )

    manifest = {
        "seed": SEED,
        "in_dim": IN_DIM,
        "out_dim": OUT_DIM,
        "page_size": PAGE_SIZE,
        "group_size": GROUP_SIZE,
        "page_count": page_count,
        "group_count": group_count,
        "batches": page_count * group_count,
        "bytes_per_batch": PAGE_SIZE + GROUP_SIZE * PAGE_SIZE,
        "bias_offset": BIAS_OFFSET,
        "quant_scale": SCALE,
        "quant_shift": SHIFT,
        "zero_point": 0,
        "x": x,
        "weights": weights,
        "bias": bias,
        "expected": expected,
    }
    (OUT / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    print(
        f"generated {page_count} pages x {group_count} groups, "
        f"{len(stream)} stream bytes, expected={expected}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
