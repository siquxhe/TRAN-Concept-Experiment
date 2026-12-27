#!/usr/bin/env python3
"""Minimal T-RAN v1.2 host-side transaction model.

This is not a live VPI/AXI/DMA driver.  It defines the register/byte
transaction sequence used by the file-backed Icarus BFM in
``tb_v12_host_driver.v`` and records a machine-readable host plan.  A future
VPI, UART, AXI-Lite or DMA transport can implement the same ``write_reg`` /
``read_reg`` / ``write_byte`` methods without changing the host policy.
"""

from __future__ import annotations

import argparse
import json
import zlib
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Iterable


REG = {
    "version": 0x00,
    "control": 0x04,
    "status": 0x08,
    "error_code": 0x0C,
    "in1": 0x10,
    "out1": 0x14,
    "in2": 0x18,
    "out2": 0x1C,
    "scale1": 0x20,
    "quant1": 0x24,
    "scale2": 0x28,
    "quant2": 0x2C,
    "bias_offset": 0x30,
    "cycles": 0x34,
    "bytes_in": 0x38,
    "bytes_out": 0x3C,
    "bridge_bytes": 0x40,
    "stall_l1": 0x44,
    "stall_l2": 0x48,
    "dimensions": 0x4C,
    "load_status": 0x50,
    "error_history": 0x54,
    "reject_counts": 0x58,
    "bias1_count": 0x5C,
    "bias2_count": 0x60,
    "descriptor_magic": 0x64,
    "load_control": 0x68,
    "load_length": 0x6C,
    "load_crc": 0x70,
    "session_status": 0x74,
    "bias1_session_count": 0x78,
    "bias2_session_count": 0x7C,
    "w2_session_count": 0x80,
    "irq_enable": 0x84,
    "irq_status": 0x88,
    "bias1_crc": 0x90,
    "bias2_crc": 0x94,
    "w2_crc": 0x98,
    "load_ctrl_reject_count": 0x9C,
    "w_reject_count": 0xA0,
}

TARGET_BIAS1 = 0
TARGET_BIAS2 = 1
TARGET_W2 = 2

IRQ_DONE = 1 << 0
IRQ_ERROR = 1 << 1
IRQ_LOAD_DONE = 1 << 2
IRQ_LOAD_ERROR = 1 << 3

ERR_LOAD_CRC = 9
ERR_LOAD_ADDR = 10
ERR_LOAD_LENGTH = 11
ERR_LOAD_ABORT = 12
ERR_W_NOT_READY = 13


@dataclass
class Transaction:
    kind: str
    address: int | None = None
    value: int | None = None
    target: int | None = None
    offset: int | None = None
    length: int | None = None
    crc32: int | None = None
    data_file: str | None = None
    note: str | None = None


@dataclass
class HostPlan:
    version: str
    mem_dir: str
    wait_mode: str
    first_latency: int
    transactions: list[dict] = field(default_factory=list)
    expected: dict = field(default_factory=dict)

    def add(self, transaction: Transaction) -> None:
        self.transactions.append(asdict(transaction))


class T_RANHost:
    """Host policy and transaction recorder.

    The actual RTL simulation is driven by the Verilog BFM.  This class keeps
    the Python-side model of CRC, load ordering, register values, IRQ masking
    and polling policy aligned with the RTL.
    """

    def __init__(
        self,
        mem_dir: str | Path,
        wait_mode: str = "poll",
        first_latency: int = 3,
    ) -> None:
        self.mem_dir = Path(mem_dir)
        self.wait_mode = wait_mode
        self.first_latency = first_latency
        self.plan = HostPlan(
            version="0x00010200",
            mem_dir=str(self.mem_dir).replace("\\", "/"),
            wait_mode=wait_mode,
            first_latency=first_latency,
        )
        self._loaded: dict[str, bytes] = {}

    @staticmethod
    def crc32_bytes(data: bytes) -> int:
        return zlib.crc32(data) & 0xFFFFFFFF

    def read_hex(self, name: str) -> bytes:
        if name not in self._loaded:
            path = self.mem_dir / name
            values = []
            for token in path.read_text(encoding="ascii").split():
                values.append(int(token, 16) & 0xFF)
            self._loaded[name] = bytes(values)
        return self._loaded[name]

    def write_reg(self, name: str, value: int, note: str | None = None) -> None:
        self.plan.add(
            Transaction(
                "write_reg",
                address=REG[name],
                value=value & 0xFFFFFFFF,
                note=note,
            )
        )

    def read_reg(self, name: str, note: str | None = None) -> None:
        self.plan.add(
            Transaction("read_reg", address=REG[name], note=note)
        )

    def arm_load(
        self,
        target: int,
        length: int,
        expected_crc: int,
        crc_enable: bool = True,
    ) -> None:
        control = (
            (1 << 0)
            | ((target & 0x3) << 1)
            | ((1 if crc_enable else 0) << 8)
        )
        self.write_reg("load_length", length, f"target={target}")
        self.write_reg("load_crc", expected_crc, f"target={target}")
        self.write_reg("load_control", control, f"arm target={target}")

    def load_file(
        self,
        target: int,
        filename: str,
        base: int = 0,
        crc_enable: bool = True,
    ) -> bytes:
        data = self.read_hex(filename)
        crc = self.crc32_bytes(data)
        self.arm_load(target, len(data), crc, crc_enable)
        self.plan.add(
            Transaction(
                "load_bytes",
                target=target,
                offset=base,
                length=len(data),
                crc32=crc,
                data_file=filename,
            )
        )
        return data

    def load_bias1(self, base: int = 64) -> bytes:
        return self.load_file(TARGET_BIAS1, "bias1.hex", base)

    def load_bias2(self, base: int = 64) -> bytes:
        return self.load_file(TARGET_BIAS2, "bias2.hex", base)

    def load_w2(self) -> bytes:
        return self.load_file(TARGET_W2, "w2.hex", 0)

    def configure_normal(self) -> None:
        values = {
            "in1": 40,
            "out1": 40,
            "in2": 40,
            "out2": 16,
            "scale1": 128,
            "quant1": (8 << 8) | 0,
            "scale2": 8,
            "quant2": (8 << 8) | 0,
            "bias_offset": 64,
        }
        for name, value in values.items():
            self.write_reg(name, value)

    def start(self) -> None:
        self.write_reg("control", 0x1, "start")

    def clear_error(self) -> None:
        self.write_reg("control", 0x4, "error_clear")

    def clear_irq(self, mask: int = 0xF) -> None:
        self.write_reg("irq_status", mask, "W1C")

    def set_irq_enable(self, mask: int) -> None:
        self.write_reg("irq_enable", mask)

    def wait_completion(self) -> None:
        if self.wait_mode == "irq":
            self.plan.add(
                Transaction(
                    "wait_irq",
                    note="poll IRQ output and read/clear irq_status",
                )
            )
        else:
            self.plan.add(
                Transaction(
                    "poll_status",
                    address=REG["status"],
                    note="poll status bit1 until done or timeout",
                )
            )

    def build_plan(self) -> dict:
        bias1 = self.read_hex("bias1.hex")
        bias2 = self.read_hex("bias2.hex")
        w2 = self.read_hex("w2.hex")
        expected = self.read_hex("expected.hex")
        self.plan.expected = {
            "bias1_bytes": len(bias1),
            "bias2_bytes": len(bias2),
            "w2_bytes": len(w2),
            "bias1_crc32": self.crc32_bytes(bias1),
            "bias2_crc32": self.crc32_bytes(bias2),
            "w2_crc32": self.crc32_bytes(w2),
            "output_bytes": len(expected),
            "output_hex": expected.hex(),
            "first_latency": self.first_latency,
            "wait_mode": self.wait_mode,
        }
        return asdict(self.plan)

    def write_plan(self, path: str | Path) -> None:
        path = Path(path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            json.dumps(self.build_plan(), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate T-RAN v1.2 host plan")
    parser.add_argument("--mem-dir", default="generated/stream_multipage")
    parser.add_argument("--output", default="results/host_transactions.json")
    parser.add_argument("--wait-mode", choices=("poll", "irq"), default="poll")
    parser.add_argument("--latency", type=int, default=3)
    args = parser.parse_args()

    host = T_RANHost(args.mem_dir, args.wait_mode, args.latency)
    # The plan records the same successful host sequence used by the BFM.
    host.set_irq_enable(0xF)
    host.load_bias1()
    host.load_bias2()
    host.load_w2()
    host.configure_normal()
    host.start()
    host.wait_completion()
    host.write_plan(args.output)
    print(f"WROTE_HOST_PLAN {args.output}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
