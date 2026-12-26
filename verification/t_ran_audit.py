#!/usr/bin/env python3
"""Independent numerical audit for the published T-RAN scheduling/fixed-point/PRAC claims.

This is NOT a reproduction of the authors' trained weights or hardware bitstream.
The paper does not release code, weights, datasets, or a fixed-point scale table,
so this script checks only the arithmetic and scheduling rules that can be
reconstructed from the text and video explanation.
"""

from __future__ import annotations

import json
import math
import random
from dataclasses import asdict, dataclass
from pathlib import Path

import numpy as np

OUT = Path(__file__).resolve().parent


def ceil_div(a: int, b: int) -> int:
    return (a + b - 1) // b


@dataclass(frozen=True)
class LayerSchedule:
    in_dim: int
    out_dim: int
    groups: int
    pages: int
    batches: int
    multiplications: int

    @property
    def valid_outputs_last_group(self) -> int:
        return self.out_dim - (self.groups - 1) * 8


def schedule_layer(in_dim: int, out_dim: int, neurons_per_group: int = 8,
                   inputs_per_page: int = 32) -> LayerSchedule:
    groups = ceil_div(out_dim, neurons_per_group)
    pages = ceil_div(in_dim, inputs_per_page)
    return LayerSchedule(
        in_dim=in_dim,
        out_dim=out_dim,
        groups=groups,
        pages=pages,
        batches=groups * pages,
        multiplications=in_dim * out_dim,
    )


def parameter_count(widths: list[int]) -> dict[str, int]:
    weights = sum(a * b for a, b in zip(widths, widths[1:]))
    biases = sum(widths[1:])
    return {"weights": weights, "biases": biases, "total": weights + biases}


def signed_int8(x: int) -> int:
    if x < -128 or x > 127:
        raise ValueError("int8 input out of range")
    return x


def low8_signed(value: int) -> int:
    """Return the signed interpretation of the low eight bits."""
    value &= 0xFF
    return value - 256 if value >= 128 else value


def int8_mac_check(seed: int = 0, trials: int = 10_000) -> dict:
    rng = random.Random(seed)
    max_exact = 0
    max_low8_error = 0
    for _ in range(trials):
        x = [signed_int8(rng.randint(-128, 127)) for _ in range(32)]
        w = [signed_int8(rng.randint(-128, 127)) for _ in range(32)]
        b = rng.randint(-128, 127)
        acc = sum(xi * wi for xi, wi in zip(x, w)) + b
        max_exact = max(max_exact, abs(acc))
        # The paper says the last layer reads the low eight bits.  This checks
        # modular wrapping only; it does not infer a Q-format/shift scale.
        wrapped = low8_signed(acc)
        wrap_consistent = (wrapped - acc) % 256 == 0
        if not wrap_consistent:
            max_low8_error = max(max_low8_error, 1)
    return {
        "trials": trials,
        "max_exact_accumulator_abs": max_exact,
        "low8_wrap_consistent": max_low8_error == 0,
        "note": "32 products of int8 values require more than 16 bits in general; "
                "the exact accumulator width/scale must be checked against the RTL.",
    }


def softmax_argmax_check() -> dict:
    rng = np.random.default_rng(1)
    failures = 0
    max_abs_after_shift = 0.0
    for _ in range(10_000):
        scores = rng.integers(-2_000_000, 2_000_000, size=84)
        shifted = scores - scores.max()
        max_abs_after_shift = max(max_abs_after_shift, abs(shifted.min()))
        if int(np.argmax(shifted)) != int(np.argmax(scores)):
            failures += 1
        # Stable softmax does not overflow for the shifted integer scores.
        p = np.exp(shifted.astype(np.float64))
        if not np.isfinite(p).all():
            failures += 1
    return {
        "trials": 10_000,
        "argmax_failures": failures,
        "largest_shifted_magnitude": float(max_abs_after_shift),
        "note": "Max subtraction preserves argmax and prevents exp overflow; "
                "integer exp implementation still needs separate verification.",
    }


def fit_rational_sum(x: np.ndarray, y: np.ndarray, b: np.ndarray) -> np.ndarray:
    """Fix denominator poles B and solve C/A by linear least squares."""
    design = np.column_stack([np.ones_like(x)] + [1.0 / (x + bi) for bi in b])
    coef, *_ = np.linalg.lstsq(design, y, rcond=None)
    return coef


def prac_eval(x: np.ndarray, coef: np.ndarray, b: np.ndarray) -> np.ndarray:
    c = coef[0]
    a = coef[1:]
    return c + np.sum(a / (x[:, None] + b[None, :]), axis=1)


def ga_search_poles(x: np.ndarray, y: np.ndarray, terms: int = 7,
                    generations: int = 120, pop_size: int = 40,
                    seed: int = 7) -> tuple[np.ndarray, np.ndarray, float]:
    """Simplified GA: B is searched; A/C are refitted linearly.

    This mirrors the paper's hybrid search at a high level, not the authors'
    exact mutation/crossover implementation.
    """
    rng = np.random.default_rng(seed)
    x_train = x[::2]
    y_train = y[::2]
    x_test = x[1::2]
    y_test = y[1::2]

    def error(b: np.ndarray) -> float:
        coef = fit_rational_sum(x_train, y_train, b)
        pred = prac_eval(x_test, coef, b)
        return float(np.max(np.abs(pred - y_test)))

    population = rng.uniform(0.05, 8.0, size=(pop_size, terms))
    fitness = np.array([error(b) for b in population])
    best_idx = int(np.argmin(fitness))
    best_b = population[best_idx].copy()
    best_err = float(fitness[best_idx])

    for gen in range(generations):
        order = np.argsort(fitness)
        elite = population[order[:max(2, pop_size // 5)]]
        children = [row.copy() for row in elite]
        while len(children) < pop_size:
            i, j = rng.choice(len(elite), size=2, replace=False)
            alpha = rng.random(terms)
            child = alpha * elite[i] + (1 - alpha) * elite[j]
            mask = rng.random(terms) < 0.18
            child[mask] *= np.exp(rng.normal(0, 0.35, size=int(mask.sum())))
            child = np.clip(child, 0.02, 20.0)
            children.append(child)
        population = np.asarray(children)
        fitness = np.array([error(b) for b in population])
        idx = int(np.argmin(fitness))
        if fitness[idx] < best_err:
            best_err = float(fitness[idx])
            best_b = population[idx].copy()

    coef = fit_rational_sum(x, y, best_b)
    dense = np.linspace(1.0, 2.0, 2001)
    dense_err = float(np.max(np.abs(prac_eval(dense, coef, best_b) - np.log2(dense))))
    return best_b, coef, dense_err


def main() -> None:
    report: dict[str, object] = {}

    full = [schedule_layer(512, 512) for _ in range(3)]
    report["full_512x3"] = {
        "per_layer": [asdict(s) for s in full],
        "total_batches": sum(s.batches for s in full),
        "total_multiplications": sum(s.multiplications for s in full),
        "expected_batches": 3072,
        "expected_multiplications": 786432,
        "pass": sum(s.batches for s in full) == 3072
        and sum(s.multiplications for s in full) == 786432,
    }

    params = parameter_count([512, 512, 512, 512])
    report["parameters"] = {
        **params,
        "video_reported_total": 787968,
        "pass": params["total"] == 787968,
    }

    table1 = [
        schedule_layer(512, 10),
        schedule_layer(10, 3),
        schedule_layer(3, 2),
    ]
    report["table1_masking"] = {
        "schedules": [asdict(s) for s in table1],
        "expected_valid_group_counts": [[8, 2], [3], [2]],
        "actual_valid_group_counts": [
            [min(8, s.out_dim) if g == 0 else s.valid_outputs_last_group
             for g in range(s.groups)]
            for s in table1
        ],
        "pass": [s.valid_outputs_last_group for s in table1] == [2, 3, 2],
    }

    # Group totals shown in Table 4.  "groups/pass" appears to count output
    # groups across all layers for the single-pass examples.
    task_widths = {
        "digit": [64, 48, 32, 74],
        "go_player": [512, 512, 512, 84],
        # Active rows are 162; Section 7.1 says padding makes the three
        # layer widths 168, 168 and 81.  Group scheduling uses padded rows.
        "go_referee_active": [162, 162, 81],
        "go_referee_padded": [162, 168, 168, 81],
        "fluid_visible_widths": [176, 256, 96],
    }
    group_totals = {}
    for name, widths in task_widths.items():
        total = 0
        layers = []
        for a, b in zip(widths, widths[1:]):
            s = schedule_layer(a, b)
            layers.append(asdict(s))
            total += s.groups
        group_totals[name] = {"total_output_groups": total, "layers": layers}
    report["table4_group_counts"] = group_totals
    report["table4_known_claims"] = {
        "digit_expected_20": group_totals["digit"]["total_output_groups"] == 20,
        "go_player_expected_139": group_totals["go_player"]["total_output_groups"] == 139,
        "go_referee_padded_expected_53": group_totals["go_referee_padded"]["total_output_groups"] == 53,
        "go_referee_active_only_groups": group_totals["go_referee_active"]["total_output_groups"],
        "fluid_from_visible_output_widths": group_totals["fluid_visible_widths"]["total_output_groups"],
        "fluid_table4_visually_read_as_53": "needs exact Table 4 definition/source text; "
                                           "176->256->96 has 32+12=44 output groups under the simple rule, "
                                           "so 53 likely uses another pass/group accounting convention or a different width",
    }

    report["int8_mac"] = int8_mac_check()
    report["softmax"] = softmax_argmax_check()

    x = np.linspace(1.0, 2.0, 401)
    y = np.log2(x)
    b, coef, dense_err = ga_search_poles(x, y, terms=7)
    report["prac_log2_fit"] = {
        "terms": 7,
        "B": [float(v) for v in b],
        "C_A": [float(v) for v in coef],
        "dense_max_abs_error": dense_err,
        "pass_synthetic_fit": dense_err < 1e-3,
        "limitation": "This is a separately fitted synthetic approximation, not the "
                      "authors' published coefficients; no coefficients were released.",
    }

    report["not_verifiable_without_release"] = [
        "actual trained weights and quantization scales",
        "digit/Go/fluid/dialogue/image/music task inputs and labels",
        "exact PRAC segment boundaries, B/A/C tables and fixed-point rounding",
        "MCHPRS/vanilla-Minecraft tick counts, block counts and timing",
        "1365 Go recommendations, 240 digit samples, 200 fluid steps and other end-to-end claims",
        "multi-network switching and external peripheral behavior",
    ]

    (OUT / "review_results.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )

    # Compact console summary.
    print(json.dumps({
        "full_512x3": report["full_512x3"]["pass"],
        "parameters": report["parameters"]["pass"],
        "table1_masking": report["table1_masking"]["pass"],
        "digit_groups": group_totals["digit"]["total_output_groups"],
        "go_player_groups": group_totals["go_player"]["total_output_groups"],
        "go_referee_padded_groups": group_totals["go_referee_padded"]["total_output_groups"],
        "fluid_groups_from_output_widths": group_totals["fluid_visible_widths"]["total_output_groups"],
        "int8_low8": report["int8_mac"]["low8_wrap_consistent"],
        "softmax": report["softmax"]["argmax_failures"] == 0,
        "prac_log2_max_error": dense_err,
    }, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
