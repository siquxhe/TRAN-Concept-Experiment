#!/usr/bin/env python3
"""T-RAN 推断版功能级架构仿真骨架 v0.1.

这不是作者发布的 RTL、红石工程或逐位复现工具。
它只用于验证分组分页、地址映射、定点累加、激活、softmax、RAM 乒乓和周期模型。

运行自测：
    python3 t_ran_sim.py --self-test

运行最小 demo：
    python3 t_ran_sim.py --demo
"""

from __future__ import annotations

import argparse
import json
import math
from dataclasses import asdict, dataclass, field
from typing import Any, Dict, List, Optional, Sequence, Tuple


# ---------------------------------------------------------------------------
# 配置
# ---------------------------------------------------------------------------

@dataclass
class SystemConfig:
    group_size: int = 8
    input_page_size: int = 32
    max_layers: int = 3
    max_neurons: int = 512

    weight_bits: int = 8
    input_bits: int = 8
    product_bits: int = 16
    acc_bits: int = 24
    bias_bits: int = 32
    output_bits: int = 8

    # saturate / wrap / raise
    acc_overflow: str = "saturate"
    rounding: str = "half_away"

    # 尾组无效 lane 的处理。True 时写 0，避免填充维度读到旧值。
    zero_padding: bool = True

    # 抽象周期。不是 Minecraft tick，必须用 MCHPRS/服务器波形校准。
    page_load_cycles: int = 1
    mac_latency_cycles: int = 1
    bias_cycles: int = 1
    activation_cycles: int = 1
    write_cycles: int = 1
    group_overhead_cycles: int = 0
    softmax_cycles_per_output: int = 1

    numeric_mode: str = "fixed"  # exact / fixed
    trace_level: str = "summary"  # off / summary / group


@dataclass
class PRACSegment:
    lower: float = -math.inf
    upper: float = math.inf
    c: float = 0.0
    a: List[float] = field(default_factory=list)
    b: List[float] = field(default_factory=list)


@dataclass
class LayerConfig:
    name: str
    in_dim: int
    out_dim: int
    activation: str = "identity"  # identity/relu/leaky_relu/softmax/prac
    weight_offset: Optional[int] = None
    bias_offset: Optional[int] = None
    input_bank: Optional[int] = None
    output_bank: Optional[int] = None

    # 定点缩放：d >> dot_shift；激活后再 >> out_shift。
    dot_shift: int = 0
    out_shift: int = 0

    # LeakyReLU 的有理数 alpha = leaky_num / 2^leaky_den_shift。
    leaky_num: int = 1
    leaky_den_shift: int = 7  # 1/128，仅为可配置默认值，不代表作者实际值

    prac_segments: List[Dict[str, Any]] = field(default_factory=list)
    denom_eps: float = 1e-12
    denom_on_zero: str = "raise"  # raise / clamp


# ---------------------------------------------------------------------------
# 基础数值工具
# ---------------------------------------------------------------------------

def signed_clip(value: int, bits: int) -> int:
    lo = -(1 << (bits - 1))
    hi = (1 << (bits - 1)) - 1
    return max(lo, min(hi, value))


def wrap_signed(value: int, bits: int) -> int:
    mask = (1 << bits) - 1
    value &= mask
    if value >= (1 << (bits - 1)):
        value -= 1 << bits
    return value


def round_shift(value: int, shift: int, mode: str = "half_away") -> int:
    """对整数执行算术右移和可配置舍入。"""
    if shift <= 0:
        return value << (-shift)

    divisor = 1 << shift

    if mode == "truncate":
        # Python 的 // 是向下取整；int() 对负数向零截断。
        return int(value / divisor)

    if mode == "floor":
        return value // divisor

    if mode == "half_away":
        if value >= 0:
            return (value + divisor // 2) // divisor
        return -((-value + divisor // 2) // divisor)

    if mode == "half_up":
        # 正数半值向上，负数半值向 +∞，与 half_away 不同。
        return math.floor(value / divisor + 0.5)

    if mode == "nearest_even":
        q, r = divmod(abs(value), divisor)
        half = divisor // 2
        if r > half or (r == half and q % 2 == 1):
            q += 1
        return q if value >= 0 else -q

    raise ValueError(f"unknown rounding mode: {mode}")


def softmax(values: Sequence[float]) -> List[float]:
    if not values:
        return []
    max_value = max(values)
    exps = [math.exp(float(v) - max_value) for v in values]
    denom = sum(exps)
    return [e / denom for e in exps]


def prac_apply(
    x: float,
    segments: Sequence[Dict[str, Any]],
    denom_eps: float = 1e-12,
    denom_on_zero: str = "raise",
    guard: Optional[Dict[str, int]] = None,
) -> float:
    """计算分段 PRAC：C_s + sum_i A_i/(x+B_i)。"""
    for seg in segments:
        lower = float(seg.get("lower", -math.inf))
        upper = float(seg.get("upper", math.inf))
        if lower <= x < upper:
            c = float(seg.get("c", 0.0))
            a = seg.get("a", [])
            b = seg.get("b", [])
            if len(a) != len(b):
                raise ValueError("PRAC segment A/B length mismatch")

            total = c
            for ai, bi in zip(a, b):
                denom = x + float(bi)
                if abs(denom) < denom_eps:
                    if guard is not None:
                        guard["denom_guard_count"] = (
                            guard.get("denom_guard_count", 0) + 1
                        )
                    if denom_on_zero == "raise":
                        raise ZeroDivisionError(
                            f"PRAC denominator near zero: x={x}, B={bi}, denom={denom}"
                        )
                    if denom_on_zero == "clamp":
                        denom = math.copysign(denom_eps, denom or 1.0)
                    else:
                        raise ValueError(
                            f"unknown denom_on_zero policy: {denom_on_zero}"
                        )
                total += float(ai) / denom
            return total

    raise ValueError(f"no PRAC segment covers x={x}")


# ---------------------------------------------------------------------------
# 存储模型
# ---------------------------------------------------------------------------

class RAMBank:
    def __init__(self, size: int):
        self.size = size
        self.data: List[int] = [0] * size

    def write(self, start: int, values: Sequence[int]) -> None:
        if start < 0 or start + len(values) > self.size:
            raise IndexError(
                f"RAM write out of range: start={start}, len={len(values)}, size={self.size}"
            )
        self.data[start:start + len(values)] = list(values)

    def read(self, start: int, count: int) -> List[int]:
        if start < 0 or start + count > self.size:
            raise IndexError(
                f"RAM read out of range: start={start}, count={count}, size={self.size}"
            )
        return list(self.data[start:start + count])


# ---------------------------------------------------------------------------
# 地址生成与参数打包
# ---------------------------------------------------------------------------

def prepare_parameter_offsets(
    layers: Sequence[LayerConfig],
    weights_by_layer: Sequence[Sequence[int]],
    biases_by_layer: Optional[Sequence[Sequence[int]]] = None,
) -> Tuple[List[int], List[int], List[int], List[int]]:
    """按行优先布局自动分配权重/偏置偏移。"""
    if len(layers) != len(weights_by_layer):
        raise ValueError("layers and weights_by_layer length mismatch")

    if biases_by_layer is None:
        biases_by_layer = [[0] * layer.out_dim for layer in layers]
    if len(layers) != len(biases_by_layer):
        raise ValueError("layers and biases_by_layer length mismatch")

    weight_offsets: List[int] = []
    bias_offsets: List[int] = []
    flat_weights: List[int] = []
    flat_biases: List[int] = []

    w_cursor = 0
    b_cursor = 0

    for layer, w, b in zip(layers, weights_by_layer, biases_by_layer):
        # 同时接受二维权重矩阵和已展平的一维权重。
        if w and isinstance(w[0], (list, tuple)):
            w = [value for row in w for value in row]

        expected_w = layer.in_dim * layer.out_dim
        expected_b = layer.out_dim
        if len(w) != expected_w:
            raise ValueError(
                f"{layer.name}: expected {expected_w} weights, got {len(w)}"
            )
        if len(b) != expected_b:
            raise ValueError(
                f"{layer.name}: expected {expected_b} biases, got {len(b)}"
            )

        weight_offsets.append(layer.weight_offset if layer.weight_offset is not None else w_cursor)
        bias_offsets.append(layer.bias_offset if layer.bias_offset is not None else b_cursor)

        flat_weights.extend(int(v) for v in w)
        flat_biases.extend(int(v) for v in b)

        w_cursor += expected_w
        b_cursor += expected_b

    return weight_offsets, bias_offsets, flat_weights, flat_biases


def read_input_page(
    bank: RAMBank,
    page: int,
    in_dim: int,
    page_size: int,
) -> List[int]:
    start = page * page_size
    available = max(0, min(page_size, in_dim - start))
    values = bank.read(start, available) if available > 0 else []
    return values + [0] * (page_size - available)


def read_weight_page(
    weights: Sequence[int],
    layer: LayerConfig,
    weight_offset: int,
    group: int,
    page: int,
    group_size: int,
    page_size: int,
) -> List[List[int]]:
    page_start = page * page_size
    remaining = max(0, min(page_size, layer.in_dim - page_start))
    rows: List[List[int]] = []

    for k in range(group_size):
        row_start = (
            weight_offset
            + (group * group_size + k) * layer.in_dim
            + page_start
        )
        row = list(weights[row_start:row_start + remaining])
        # 最后一页的不存在输入位置、以及尾组不存在的输出行都补 0。
        row.extend([0] * (page_size - len(row)))
        rows.append(row)

    return rows


# ---------------------------------------------------------------------------
# 激活
# ---------------------------------------------------------------------------

def activate_scalar(
    z: int,
    layer: LayerConfig,
    cfg: SystemConfig,
    guard: Dict[str, int],
) -> Any:
    if layer.activation == "identity":
        return z

    if layer.activation == "relu":
        return max(0, z)

    if layer.activation == "leaky_relu":
        if z >= 0:
            return z
        # alpha = leaky_num / 2^leaky_den_shift
        scaled = z * layer.leaky_num
        return round_shift(scaled, layer.leaky_den_shift, cfg.rounding)

    if layer.activation == "prac":
        return prac_apply(
            float(z),
            layer.prac_segments,
            layer.denom_eps,
            layer.denom_on_zero,
            guard,
        )

    if layer.activation == "softmax":
        # softmax 必须全局归约，这里只保留 logit。
        return z

    raise ValueError(f"unknown activation: {layer.activation}")


# ---------------------------------------------------------------------------
# 仿真主流程
# ---------------------------------------------------------------------------

def run_t_ran(
    initial_input: Sequence[int],
    layers: Sequence[LayerConfig],
    weights_by_layer: Sequence[Sequence[int]],
    biases_by_layer: Optional[Sequence[Sequence[int]]] = None,
    cfg: Optional[SystemConfig] = None,
) -> Dict[str, Any]:
    cfg = cfg or SystemConfig()

    if len(layers) > cfg.max_layers:
        raise ValueError(f"at most {cfg.max_layers} layers")

    weight_offsets, bias_offsets, flat_weights, flat_biases = prepare_parameter_offsets(
        layers, weights_by_layer, biases_by_layer
    )

    banks = [RAMBank(cfg.max_neurons), RAMBank(cfg.max_neurons)]
    banks[0].write(0, list(initial_input))

    current_bank = 0
    total_cycles = 0
    total_batches = 0
    total_macs = 0
    layer_reports: List[Dict[str, Any]] = []
    trace: List[Dict[str, Any]] = []

    for li, layer in enumerate(layers):
        if layer.in_dim > cfg.max_neurons or layer.out_dim > cfg.max_neurons:
            raise ValueError(f"{layer.name}: dimension exceeds max_neurons")

        groups = math.ceil(layer.out_dim / cfg.group_size)
        pages = math.ceil(layer.in_dim / cfg.input_page_size)
        batches = groups * pages
        macs = layer.in_dim * layer.out_dim

        input_bank = layer.input_bank if layer.input_bank is not None else current_bank
        output_bank = layer.output_bank if layer.output_bank is not None else 1 - input_bank

        if input_bank not in (0, 1) or output_bank not in (0, 1):
            raise ValueError("bank id must be 0 or 1")
        if input_bank == output_bank:
            raise ValueError("ping-pong layers must use distinct input/output banks")

        guard: Dict[str, int] = {"denom_guard_count": 0}
        max_acc_abs = 0
        overflow_count = 0
        layer_cycles = 0
        valid_logits: List[Any] = []
        outputs: List[Any] = [None] * layer.out_dim

        for g in range(groups):
            valid = min(cfg.group_size, layer.out_dim - g * cfg.group_size)
            acc = [0] * cfg.group_size
            group_cycles = 0

            for p in range(pages):
                x_page = read_input_page(
                    banks[input_bank], p, layer.in_dim, cfg.input_page_size
                )
                w_page = read_weight_page(
                    flat_weights,
                    layer,
                    weight_offsets[li],
                    g,
                    p,
                    cfg.group_size,
                    cfg.input_page_size,
                )

                for k in range(cfg.group_size):
                    page_sum = 0
                    for j in range(cfg.input_page_size):
                        page_sum += x_page[j] * w_page[k][j]

                    if cfg.numeric_mode == "fixed":
                        before = acc[k]
                        acc[k] += page_sum
                        if cfg.acc_overflow == "raise":
                            if acc[k] < -(1 << (cfg.acc_bits - 1)) or acc[k] > (
                                (1 << (cfg.acc_bits - 1)) - 1
                            ):
                                raise OverflowError(
                                    f"{layer.name} g={g} p={p} k={k}: "
                                    f"acc={acc[k]} exceeds {cfg.acc_bits} bits"
                                )
                        elif cfg.acc_overflow == "saturate":
                            if acc[k] != signed_clip(acc[k], cfg.acc_bits):
                                overflow_count += 1
                            acc[k] = signed_clip(acc[k], cfg.acc_bits)
                        elif cfg.acc_overflow == "wrap":
                            wrapped = wrap_signed(acc[k], cfg.acc_bits)
                            if wrapped != acc[k]:
                                overflow_count += 1
                            acc[k] = wrapped
                        else:
                            raise ValueError(
                                f"unknown acc_overflow: {cfg.acc_overflow}"
                            )
                        max_acc_abs = max(max_acc_abs, abs(acc[k]))
                    else:
                        acc[k] += page_sum
                        max_acc_abs = max(max_acc_abs, abs(acc[k]))

                group_cycles += cfg.page_load_cycles + cfg.mac_latency_cycles

            group_cycles += cfg.bias_cycles

            for k in range(cfg.group_size):
                bias = 0
                if k < valid and flat_biases:
                    bias = flat_biases[bias_offsets[li] + g * cfg.group_size + k]

                z = acc[k] + bias

                if cfg.numeric_mode == "fixed":
                    z = round_shift(z, layer.dot_shift, cfg.rounding)

                y = activate_scalar(z, layer, cfg, guard)

                if k < valid:
                    if layer.activation == "softmax":
                        valid_logits.append(z)
                        outputs[g * cfg.group_size + k] = z
                    else:
                        if cfg.numeric_mode == "fixed" and layer.activation != "prac":
                            y = round_shift(y, layer.out_shift, cfg.rounding)
                            y = signed_clip(y, cfg.output_bits)
                        outputs[g * cfg.group_size + k] = y
                        banks[output_bank].write(
                            g * cfg.group_size + k, [y]
                        )
                    group_cycles += cfg.activation_cycles + cfg.write_cycles
                else:
                    if cfg.zero_padding:
                        banks[output_bank].write(g * cfg.group_size + k, [0])
                    group_cycles += cfg.write_cycles

            group_cycles += cfg.group_overhead_cycles
            layer_cycles += group_cycles

            if cfg.trace_level == "group":
                trace.append({
                    "layer": layer.name,
                    "group": g,
                    "valid": valid,
                    "pages": pages,
                    "acc": list(acc),
                    "outputs": outputs[g * cfg.group_size:(g + 1) * cfg.group_size],
                    "cycles": group_cycles,
                })

        if layer.activation == "softmax":
            probs = softmax(valid_logits)
            if len(probs) != layer.out_dim:
                raise RuntimeError("softmax valid count mismatch")
            for n, value in enumerate(probs):
                outputs[n] = value
                banks[output_bank].write(n, [value])
            layer_cycles += layer.out_dim * cfg.softmax_cycles_per_output

        total_cycles += layer_cycles
        total_batches += batches
        total_macs += macs
        current_bank = output_bank

        layer_reports.append({
            "name": layer.name,
            "in_dim": layer.in_dim,
            "out_dim": layer.out_dim,
            "groups": groups,
            "pages": pages,
            "batches": batches,
            "multiplications": macs,
            "cycles": layer_cycles,
            "max_acc_abs": max_acc_abs,
            "overflow_count": overflow_count,
            "denom_guard_count": guard["denom_guard_count"],
            "input_bank": input_bank,
            "output_bank": output_bank,
            "activation": layer.activation,
        })

    if cfg.trace_level == "summary":
        trace = []

    return {
        "outputs": outputs,
        "output_bank": current_bank,
        "cycles": total_cycles,
        "batches": total_batches,
        "multiplications": total_macs,
        "layers": layer_reports,
        "trace": trace,
        "config": asdict(cfg),
    }


# ---------------------------------------------------------------------------
# 自测
# ---------------------------------------------------------------------------

def _zero_weights(layers: Sequence[LayerConfig]) -> List[List[int]]:
    return [[0] * (l.in_dim * l.out_dim) for l in layers]


def run_self_tests() -> None:
    # 1. 满配调度和参数规模。
    full_layers = [
        LayerConfig(f"l{i}", 512, 512) for i in range(3)
    ]
    result = run_t_ran([0] * 512, full_layers, _zero_weights(full_layers))
    assert result["batches"] == 3072
    assert result["multiplications"] == 786432
    assert [x["groups"] for x in result["layers"]] == [64, 64, 64]
    assert [x["pages"] for x in result["layers"]] == [16, 16, 16]

    # 2. 尾组掩码和填充清零。
    mask_layer = LayerConfig("mask", 10, 10, activation="relu")
    mask_result = run_t_ran(
        [1] * 10,
        [mask_layer],
        [[1] * 100],
        [[0] * 10],
        SystemConfig(trace_level="off"),
    )
    assert mask_result["layers"][0]["groups"] == 2
    assert mask_result["outputs"][:10] == [10] * 10

    # 3. one-hot 输入与权重列。
    onehot_layer = LayerConfig("onehot", 3, 8, activation="identity")
    w = [[1 if i == 0 else 0 for i in range(3)] for _ in range(8)]
    b = [10 + n for n in range(8)]
    onehot = run_t_ran([1, 0, 0], [onehot_layer], [w], [b])
    assert onehot["outputs"] == [11 + n for n in range(8)]

    # 4. 跨页累加：33 个输入，最后一个为 2，其余为 1，期望 34。
    page_layer = LayerConfig("page33", 33, 8, activation="identity")
    w33 = [[1] * 33 for _ in range(8)]
    x33 = [1] * 33
    x33[-1] = 2
    page_result = run_t_ran(x33, [page_layer], [w33], [[0] * 8])
    assert page_result["layers"][0]["pages"] == 2
    assert page_result["outputs"] == [34] * 8

    # 5. softmax 全局归约和 argmax。
    soft_layer = LayerConfig("soft", 3, 3, activation="softmax")
    identity_w = [
        [1, 0, 0],
        [0, 1, 0],
        [0, 0, 1],
    ]
    soft_result = run_t_ran([1, 2, 3], [soft_layer], [identity_w])
    probs = soft_result["outputs"]
    assert abs(sum(probs) - 1.0) < 1e-12
    assert max(range(3), key=lambda i: probs[i]) == 2

    # 6. A/B 乒乓。
    pingpong_layers = [
        LayerConfig("a", 4, 4, activation="identity"),
        LayerConfig("b", 4, 2, activation="identity"),
    ]
    pp = run_t_ran(
        [1, 2, 3, 4],
        pingpong_layers,
        [[1] * 16, [1] * 8],
        [[0] * 4, [0] * 2],
    )
    assert [x["input_bank"] for x in pp["layers"]] == [0, 1]
    assert [x["output_bank"] for x in pp["layers"]] == [1, 0]
    assert pp["outputs"] == [40, 40]

    # 7. 饱和/回绕。
    assert signed_clip(524288, 20) == (1 << 19) - 1
    assert wrap_signed(524288, 20) == -(1 << 19)
    overflow_cfg = SystemConfig(acc_bits=8, acc_overflow="saturate")
    overflow_layer = LayerConfig("overflow", 32, 8, activation="identity")
    overflow = run_t_ran(
        [127] * 32,
        [overflow_layer],
        [[[127] * 32 for _ in range(8)]],
        [[0] * 8],
        overflow_cfg,
    )
    assert overflow["outputs"] == [127] * 8
    assert overflow["layers"][0]["overflow_count"] > 0

    # 8. PRAC 公式和分母保护。
    seg = [{"lower": -math.inf, "upper": math.inf, "c": 0.0, "a": [1.0], "b": [1.0]}]
    assert abs(prac_apply(0.0, seg) - 1.0) < 1e-12
    guard: Dict[str, int] = {}
    try:
        prac_apply(-1.0, seg, denom_on_zero="raise", guard=guard)
    except ZeroDivisionError:
        pass
    else:
        raise AssertionError("expected PRAC denominator error")
    assert guard["denom_guard_count"] == 1

    print("all self-tests passed")


def demo() -> None:
    layers = [
        LayerConfig("hidden", 3, 4, activation="relu"),
        LayerConfig("out", 4, 2, activation="softmax"),
    ]
    w1 = [
        [1, 0, 0],
        [0, 1, 0],
        [0, 0, 1],
        [1, 1, 1],
    ]
    b1 = [0, 0, 0, -1]
    w2 = [
        [1, 0, 0, 0],
        [0, 1, 0, 0],
    ]
    b2 = [0, 0]
    result = run_t_ran(
        [1, 2, 3],
        layers,
        [w1, w2],
        [b1, b2],
        SystemConfig(numeric_mode="exact", trace_level="group"),
    )
    print(json.dumps(result, ensure_ascii=False, indent=2))


def main() -> None:
    parser = argparse.ArgumentParser(description="T-RAN architecture simulation skeleton")
    parser.add_argument("--self-test", action="store_true", help="run built-in tests")
    parser.add_argument("--demo", action="store_true", help="run a tiny two-layer demo")
    args = parser.parse_args()

    if args.self_test:
        run_self_tests()
    elif args.demo:
        demo()
    else:
        parser.print_help()


if __name__ == "__main__":
    main()
