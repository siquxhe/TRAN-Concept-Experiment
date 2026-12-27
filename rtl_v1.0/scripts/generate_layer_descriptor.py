#!/usr/bin/env python3
"""Generate the v1.1 versioned layer descriptor and RTL config header.

This is a descriptor *雏形*: it freezes the current 40->40->16 network layout
and provides a machine-readable binary/header.  It does not yet make the RTL
support arbitrary dimensions or arbitrary layer counts.
"""

from __future__ import annotations

import json
import struct
import zlib
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / "generated" / "stream_multipage" / "manifest.json"
OUT_DIR = ROOT / "generated" / "descriptor"
RTL_HEADER = ROOT / "rtl" / "t_ran_generated_config.vh"

DESCRIPTOR_VERSION = 1
HEADER_SIZE = 64
LAYER_SIZE = 128
MAGIC = b"TRND"
ACTIVATION_RELU = 1

# Layer record fields:
# 8 x uint16: in/out/page/group/page_count/group_count/bias_offset/bias_bytes
# 6 x uint32: weight_offset/weight_bytes/x_offset/x_bytes/weight_stride/scale
# 4 x uint8 : shift/zero_point/activation/flags
# 2 x uint32: prac_offset/prac_bytes
LAYER_FMT = "<8H6I4B2I"
LAYER_FMT_SIZE = struct.calcsize(LAYER_FMT)


def _activation_code(name: str) -> int:
    if name == "relu":
        return ACTIVATION_RELU
    return 0


def build_layer_record(layer: dict, index: int) -> bytes:
    page_size = int(layer["page_size"])
    group_size = int(layer["group_size"])
    group_count = int(layer["group_count"])
    bias_bytes = group_count * group_size
    scale = int(layer["scale"])
    shift = int(layer["shift"])
    zero_point = int(layer.get("zero_point", 0))

    if index == 0:
        # The generated first-layer stream is X page followed by all W pages
        # for one (group, page) batch.
        x_offset = 0
        x_bytes = page_size
        weight_offset = page_size
        weight_bytes = group_size * page_size
        weight_stride = page_size + group_size * page_size
        weight_layout = "x_then_weight_per_group_page"
    else:
        # Layer 2 weights are a separate flattened ROM image; the X bridge
        # supplies the incoming activations.
        x_offset = 0
        x_bytes = page_size
        weight_offset = 0
        weight_bytes = int(layer.get("weight_bytes", 0)) or (
            group_count * page_size * group_size
        )
        weight_stride = group_size * page_size
        weight_layout = "flat_weight_pages"

    flags = 0x1 | 0x2  # quantized and activation present
    record = struct.pack(
        LAYER_FMT,
        int(layer["in_dim"]),
        int(layer["out_dim"]),
        page_size,
        group_size,
        int(layer["page_count"]),
        group_count,
        int(layer["bias_offset"]),
        bias_bytes,
        weight_offset,
        weight_bytes,
        x_offset,
        x_bytes,
        weight_stride,
        scale,
        shift,
        zero_point,
        _activation_code(str(layer.get("activation", "none"))),
        flags,
        0,  # prac_offset: no PRAC segment in this fixed baseline
        0,  # prac_bytes
    )
    if len(record) != LAYER_FMT_SIZE:
        raise AssertionError("layer record packing size mismatch")
    return record + b"\x00" * (LAYER_SIZE - len(record))


def build_descriptor(manifest: dict) -> tuple[bytes, dict]:
    layers = manifest["layers"]
    body = b"".join(build_layer_record(layer, i) for i, layer in enumerate(layers))
    crc = zlib.crc32(body) & 0xFFFFFFFF
    total_size = HEADER_SIZE + len(body)

    # Header: magic, version, header size, flags, layer count, reserved,
    # total size, layer size, body CRC32.  Remaining bytes are reserved.
    header = struct.pack(
        "<4sHHIHHIII",
        MAGIC,
        DESCRIPTOR_VERSION,
        HEADER_SIZE,
        0x1,  # binary descriptor valid
        len(layers),
        0,
        total_size,
        LAYER_SIZE,
        crc,
    )
    header += b"\x00" * (HEADER_SIZE - len(header))

    metadata = {
        "magic": MAGIC.decode("ascii"),
        "version": DESCRIPTOR_VERSION,
        "header_size": HEADER_SIZE,
        "layer_size": LAYER_SIZE,
        "layer_count": len(layers),
        "total_size": total_size,
        "body_crc32": f"0x{crc:08x}",
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
        "source_manifest": "generated/stream_multipage/manifest.json",
        "note": (
            "v1.1 descriptor is a frozen-layout and validation artifact. "
            "The RTL still instantiates the fixed 40->40->16 network; runtime "
            "parsing and arbitrary shapes are v1.5 work."
        ),
        "layers": [],
    }

    for i, layer in enumerate(layers):
        group_count = int(layer["group_count"])
        page_size = int(layer["page_size"])
        group_size = int(layer["group_size"])
        metadata["layers"].append(
            {
                "index": i,
                "name": layer.get("name", f"layer{i}"),
                "in_dim": int(layer["in_dim"]),
                "out_dim": int(layer["out_dim"]),
                "page_size": page_size,
                "group_size": group_size,
                "page_count": int(layer["page_count"]),
                "group_count": group_count,
                "bias_offset": int(layer["bias_offset"]),
                "bias_bytes": group_count * group_size,
                "scale": int(layer["scale"]),
                "shift": int(layer["shift"]),
                "zero_point": int(layer.get("zero_point", 0)),
                "activation": layer.get("activation", "none"),
                "weight_layout": (
                    "x_then_weight_per_group_page" if i == 0 else "flat_weight_pages"
                ),
                "prac_offset": 0,
                "prac_bytes": 0,
            }
        )

    return header + body, metadata


def write_rtl_header(manifest: dict) -> None:
    l1, l2 = manifest["layers"]
    text = f"""// Auto-generated by generate_layer_descriptor.py.  Do not edit by hand.
// Frozen T-RAN v1.1 fixed network configuration.
`ifndef T_RAN_GENERATED_CONFIG_VH
`define T_RAN_GENERATED_CONFIG_VH

`define T_RAN_CONFIG_VERSION 32'h00010200
`define T_RAN_PAGE_SIZE {int(l1['page_size'])}
`define T_RAN_GROUP_SIZE {int(l1['group_size'])}
`define T_RAN_DATA_W 8
`define T_RAN_ACC_W 24
`define T_RAN_RAM_W 512
`define T_RAN_RAM_ADDR_W 10
`define T_RAN_BIAS_W 4096
`define T_RAN_B_ADDR_W 12
`define T_RAN_QUANT_EN 1
`define T_RAN_TIMEOUT_CYCLES 20000
`define T_RAN_W_ROM_WORDS 1024

`define T_RAN_IN1 {int(l1['in_dim'])}
`define T_RAN_OUT1 {int(l1['out_dim'])}
`define T_RAN_IN2 {int(l2['in_dim'])}
`define T_RAN_OUT2 {int(l2['out_dim'])}
`define T_RAN_PAGES2 {int(l2['page_count'])}
`define T_RAN_BATCHES2 {int(l2['page_count']) * int(l2['group_count'])}
`define T_RAN_BIAS_OFFSET {int(l1['bias_offset'])}
`define T_RAN_SCALE1 {int(l1['scale'])}
`define T_RAN_SHIFT1 {int(l1['shift'])}
`define T_RAN_ZP1 {int(l1.get('zero_point', 0))}
`define T_RAN_SCALE2 {int(l2['scale'])}
`define T_RAN_SHIFT2 {int(l2['shift'])}
`define T_RAN_ZP2 {int(l2.get('zero_point', 0))}

`endif
"""
    RTL_HEADER.write_text(text, encoding="utf-8", newline="\n")


def parse_descriptor(data: bytes) -> dict:
    if len(data) < HEADER_SIZE or data[:4] != MAGIC:
        raise ValueError("invalid T-RAN descriptor magic or truncated header")
    (magic, version, header_size, flags, layer_count, _reserved, total_size,
     layer_size, body_crc) = struct.unpack_from(
        "<4sHHIHHIII", data, 0
    )
    if header_size != HEADER_SIZE or layer_size != LAYER_SIZE:
        raise ValueError("unsupported descriptor header/layout")
    if total_size != len(data):
        raise ValueError("descriptor total size mismatch")
    body = data[HEADER_SIZE:]
    if (zlib.crc32(body) & 0xFFFFFFFF) != body_crc:
        raise ValueError("descriptor body CRC mismatch")

    layers = []
    for i in range(layer_count):
        record = body[i * layer_size:(i + 1) * layer_size]
        fields = struct.unpack(LAYER_FMT, record[:LAYER_FMT_SIZE])
        (in_dim, out_dim, page_size, group_size, page_count, group_count,
         bias_offset, bias_bytes, weight_offset, weight_bytes, x_offset,
         x_bytes, weight_stride, scale, shift, zero_point, activation,
         flags_byte, prac_offset, prac_bytes) = fields
        layers.append(
            {
                "in_dim": in_dim,
                "out_dim": out_dim,
                "page_size": page_size,
                "group_size": group_size,
                "page_count": page_count,
                "group_count": group_count,
                "bias_offset": bias_offset,
                "bias_bytes": bias_bytes,
                "weight_offset": weight_offset,
                "weight_bytes": weight_bytes,
                "x_offset": x_offset,
                "x_bytes": x_bytes,
                "weight_stride": weight_stride,
                "scale": scale,
                "shift": shift,
                "zero_point": zero_point,
                "activation": activation,
                "flags": flags_byte,
                "prac_offset": prac_offset,
                "prac_bytes": prac_bytes,
            }
        )
    return {
        "magic": magic.decode("ascii"),
        "version": version,
        "flags": flags,
        "layer_count": layer_count,
        "total_size": total_size,
        "layers": layers,
    }


def main() -> int:
    if not MANIFEST.exists():
        raise FileNotFoundError(f"missing generated manifest: {MANIFEST}")
    manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    binary, metadata = build_descriptor(manifest)
    bin_path = OUT_DIR / "t_ran_layer_descriptor_v1_1.bin"
    json_path = OUT_DIR / "t_ran_layer_descriptor_v1_1.json"
    bin_path.write_bytes(binary)
    json_path.write_text(
        json.dumps(metadata, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    write_rtl_header(manifest)

    parsed = parse_descriptor(bin_path.read_bytes())
    if parsed["layer_count"] != len(manifest["layers"]):
        raise AssertionError("descriptor layer count mismatch")
    print(
        f"generated descriptor {bin_path.relative_to(ROOT)} "
        f"({len(binary)} bytes), JSON and RTL config header"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
