#!/usr/bin/env python3
"""Generate the v0.7 two-layer streamed network.

Layer 1: 40 -> 16, Q8 scale 128, ReLU.
Layer 2: 16 -> 16, Q8 scale 64, ReLU.

Layer 1's quantized output is used directly as layer 2's X stream.  The test
bench reads the first output RAM through t_ran_output_to_x_bridge, pads the
16 valid X lanes to a 32-byte page, and streams layer-2 weights from a ROM.
"""

from __future__ import annotations

import json
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "generated" / "stream_network"
OUT.mkdir(parents=True, exist_ok=True)

SEED = 20261228
IN1 = 40
H1 = 16
IN2 = H1
H2 = 16
PAGE_SIZE = 32
GROUP_SIZE = 8
BIAS_OFFSET = 64
SCALE1 = 128
SCALE2 = 64
SHIFT = 8


def s8(value: int) -> int:
    value &= 0xFF
    return value - 256 if value >= 128 else value


def quant_relu(value: int, bias: int, scale: int) -> int:
    total = value + bias
    if total < 0:
        return 0
    rounded = (total * scale + (1 << (SHIFT - 1))) >> SHIFT
    return max(-128, min(127, rounded))


def write_hex(path: Path, values: list[int]) -> None:
    path.write_text(
        "\n".join(f"{s8(v) & 0xFF:02x}" for v in values) + "\n",
        encoding="ascii",
    )


def page_stream(
    x: list[int],
    weights: list[list[int]],
    in_dim: int,
    out_dim: int,
) -> list[int]:
    page_count = (in_dim + PAGE_SIZE - 1) // PAGE_SIZE
    group_count = (out_dim + GROUP_SIZE - 1) // GROUP_SIZE
    stream: list[int] = []

    for group in range(group_count):
        for page in range(page_count):
            x_page = [0] * PAGE_SIZE
            for j in range(PAGE_SIZE):
                idx = page * PAGE_SIZE + j
                if idx < in_dim:
                    x_page[j] = x[idx]

            w_page: list[int] = []
            for k in range(GROUP_SIZE):
                out_idx = group * GROUP_SIZE + k
                for j in range(PAGE_SIZE):
                    idx = page * PAGE_SIZE + j
                    if out_idx < out_dim and idx < in_dim:
                        w_page.append(weights[out_idx][idx])
                    else:
                        w_page.append(0)

            stream.extend(s8(v) for v in x_page)
            stream.extend(s8(v) for v in w_page)

    return stream


def weight_pages(weights: list[list[int]], in_dim: int) -> list[int]:
    """Concatenate W pages in (group, page) order for one input page."""
    page_count = (in_dim + PAGE_SIZE - 1) // PAGE_SIZE
    group_count = (len(weights) + GROUP_SIZE - 1) // GROUP_SIZE
    result: list[int] = []

    for group in range(group_count):
        for page in range(page_count):
            for k in range(GROUP_SIZE):
                out_idx = group * GROUP_SIZE + k
                for j in range(PAGE_SIZE):
                    idx = page * PAGE_SIZE + j
                    if out_idx < len(weights) and idx < in_dim:
                        result.append(weights[out_idx][idx])
                    else:
                        result.append(0)

    return result


def bias_image(bias: list[int]) -> list[int]:
    padded = bias + [0] * (GROUP_SIZE * ((len(bias) + GROUP_SIZE - 1) // GROUP_SIZE)
                          - len(bias))
    return padded + [0] * 16


def main() -> int:
    rng = random.Random(SEED)

    x0 = [rng.randint(-4, 4) for _ in range(IN1)]
    w1 = [[rng.randint(-2, 2) for _ in range(IN1)] for _ in range(H1)]
    b1 = [rng.randint(-2, 2) for _ in range(H1)]

    h1 = []
    for n in range(H1):
        acc = sum(x0[j] * w1[n][j] for j in range(IN1))
        h1.append(quant_relu(acc, b1[n], SCALE1))

    w2 = [[rng.randint(-1, 1) for _ in range(IN2)] for _ in range(H2)]
    b2 = [rng.randint(-2, 2) for _ in range(H2)]

    y2 = []
    for n in range(H2):
        acc = sum(h1[j] * w2[n][j] for j in range(IN2))
        y2.append(quant_relu(acc, b2[n], SCALE2))

    stream1 = page_stream(x0, w1, IN1, H1)
    w2_stream = weight_pages(w2, IN2)
    bias1 = bias_image(b1)
    bias2 = bias_image(b2)

    write_hex(OUT / "stream1.hex", stream1)
    write_hex(OUT / "w2.hex", w2_stream)
    write_hex(OUT / "bias1.hex", bias1)
    write_hex(OUT / "bias2.hex", bias2)
    write_hex(OUT / "expected_h1.hex", h1)
    write_hex(OUT / "expected.hex", y2)

    manifest = {
        "seed": SEED,
        "layers": [
            {
                "name": "layer1",
                "in_dim": IN1,
                "out_dim": H1,
                "page_size": PAGE_SIZE,
                "group_size": GROUP_SIZE,
                "page_count": (IN1 + PAGE_SIZE - 1) // PAGE_SIZE,
                "group_count": (H1 + GROUP_SIZE - 1) // GROUP_SIZE,
                "bias_offset": BIAS_OFFSET,
                "scale": SCALE1,
                "shift": SHIFT,
                "zero_point": 0,
                "activation": "relu",
                "x": x0,
                "weights": w1,
                "bias": b1,
                "output": h1,
            },
            {
                "name": "layer2",
                "in_dim": IN2,
                "out_dim": H2,
                "page_size": PAGE_SIZE,
                "group_size": GROUP_SIZE,
                "page_count": 1,
                "group_count": (H2 + GROUP_SIZE - 1) // GROUP_SIZE,
                "bias_offset": BIAS_OFFSET,
                "scale": SCALE2,
                "shift": SHIFT,
                "zero_point": 0,
                "activation": "relu",
                "weights": w2,
                "bias": b2,
                "output": y2,
            },
        ],
        "stream1_bytes": len(stream1),
        "w2_bytes": len(w2_stream),
        "expected_h1": h1,
        "expected_output": y2,
        "note": "Layer 1 output RAM is read by the X feeder and padded to 32 "
                "bytes for layer 2; layer 2 weights come from a separate ROM.",
    }
    (OUT / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8"
    )

    print(
        f"generated layer1 {IN1}->{H1}, layer2 {IN2}->{H2}; "
        f"h1={h1}, y2={y2}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
