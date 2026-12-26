#!/usr/bin/env python3
"""Generate a deterministic two-layer int8 network and RTL ROM images.

The generated Python reference uses the same semantics as the RTL:
  acc = sum(x*w) + bias
  ReLU if activation=1
  q = saturate_s8(round_half_up(acc*scale/2^shift) + zero_point)

Only the valid input/output lanes are meaningful.  The byte images contain
the first 32 input slots and the weight/bias bytes used by both layers;
invalid page lanes are zero-padded by the FSM and need not be initialized.
"""

from __future__ import annotations

import json
import random
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "generated" / "e2e"

IN1 = 4
H1 = 4
OUT2 = 2
SCALE = 128
SHIFT = 8
ZP = 0
SEED = 20261226


def s8(x: int) -> int:
    if x > 127:
        return 127
    if x < -128:
        return -128
    return x


def quantize_nonnegative(acc: int) -> int:
    """Round half up for ReLU outputs; acc is guaranteed nonnegative."""
    rounded = (acc * SCALE + (1 << (SHIFT - 1))) >> SHIFT
    return s8(rounded + ZP)


def write_hex(path: Path, values: list[int]) -> None:
    path.write_text("\n".join(f"{v & 0xFF:02x}" for v in values) + "\n",
                    encoding="ascii")


def main() -> int:
    rng = random.Random(SEED)
    OUT.mkdir(parents=True, exist_ok=True)

    x0 = [1, 2, 3, 4]

    # Layer 1: 4->4, ReLU + affine quantization.
    w1 = [[rng.randint(-1, 1) for _ in range(IN1)] for _ in range(H1)]
    b1 = [rng.randint(-1, 1) for _ in range(H1)]
    h1 = []
    for n in range(H1):
        acc = sum(x0[j] * w1[n][j] for j in range(IN1)) + b1[n]
        if acc < 0:
            acc = 0
        h1.append(quantize_nonnegative(acc))

    # Layer 2: 4->2, ReLU + same quantization.
    w2 = [[rng.randint(-1, 1) for _ in range(H1)] for _ in range(OUT2)]
    b2 = [rng.randint(-1, 1) for _ in range(OUT2)]
    y = []
    for n in range(OUT2):
        acc = sum(h1[j] * w2[n][j] for j in range(H1)) + b2[n]
        if acc < 0:
            acc = 0
        y.append(quantize_nonnegative(acc))

    # Row-major weight images. Layer 1 starts at 0; layer 2 starts after 4*4.
    w1_flat = [v for row in w1 for v in row]
    w2_flat = [v for row in w2 for v in row]
    weight = w1_flat + w2_flat
    assert len(w1_flat) == 16 and len(w2_flat) == 8

    # Bias image: layer 1 at 0, layer 2 at 16.  Pad through the second
    # group's invalid lanes so tail outputs have deterministic zero bias.
    bias = b1 + [0] * (16 - len(b1)) + b2
    bias += [0] * (32 - len(bias))

    # Input page A has 32 slots; the FSM zero-pads invalid slots.
    input_a = x0 + [0] * (32 - len(x0))

    # Output image compares the two valid lanes and explicit tail zeros.
    expected = y + [0] * (8 - len(y))

    write_hex(OUT / "input_a.hex", input_a)
    write_hex(OUT / "weight.hex", weight)
    write_hex(OUT / "bias.hex", bias)
    write_hex(OUT / "expected.hex", expected)

    manifest = {
        "seed": SEED,
        "layers": [
            {
                "name": "layer1",
                "in_dim": IN1,
                "out_dim": H1,
                "weight_offset": 0,
                "bias_offset": 0,
                "input_bank": 0,
                "output_bank": 1,
                "activation": "relu",
                "weights": w1,
                "bias": b1,
                "quant_scale": SCALE,
                "quant_shift": SHIFT,
                "zero_point": ZP,
                "output": h1,
            },
            {
                "name": "layer2",
                "in_dim": H1,
                "out_dim": OUT2,
                "weight_offset": 16,
                "bias_offset": 16,
                "input_bank": 1,
                "output_bank": 0,
                "activation": "relu",
                "weights": w2,
                "bias": b2,
                "quant_scale": SCALE,
                "quant_shift": SHIFT,
                "zero_point": ZP,
                "output": y,
            },
        ],
        "initial_input": x0,
        "expected_output": expected,
        "note": "Layer 1 output bank B becomes layer 2 input bank B; layer 2 "
                "writes bank A, exercising ping-pong without a copy.",
    }
    (OUT / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    print(json.dumps(manifest, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
