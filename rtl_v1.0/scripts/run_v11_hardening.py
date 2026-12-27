#!/usr/bin/env python3
"""Run T-RAN v1.1 deterministic hardening tests across several LFSR seeds."""

from __future__ import annotations

import importlib.util
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / "rtl"
RESULTS = ROOT / "results"
GENERATED = ROOT / "generated"
RESULTS.mkdir(exist_ok=True)

SOURCES = [
    RTL / "t_ran_prefetch_scheduler.v",
    RTL / "t_ran_mac_core.v",
    RTL / "t_ran_byte_ram.v",
    RTL / "t_ran_stream_layer_engine.v",
    RTL / "t_ran_sync_byte_reader.v",
    RTL / "t_ran_sync_byte_rom.v",
    RTL / "t_ran_sync_weight_ram.v",
    RTL / "t_ran_load_session.v",
    RTL / "t_ran_output_to_x_bridge.v",
    RTL / "t_ran_valid_ready_watchdog.v",
    RTL / "t_ran_output_streamer.v",
    RTL / "t_ran_accelerator.v",
    RTL / "tb_v11_hardening.v",
]
SIM = RESULTS / "v11_hardening.vvp"
SEEDS = [101, 202, 303]


def run(cmd, cwd=None):
    return subprocess.run(cmd, text=True, capture_output=True, cwd=cwd, check=False)


def validate_descriptor() -> dict:
    script = ROOT / "scripts" / "generate_layer_descriptor.py"
    spec = importlib.util.spec_from_file_location("generate_layer_descriptor", script)
    if spec is None or spec.loader is None:
        raise RuntimeError("cannot load descriptor generator")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    manifest_path = GENERATED / "stream_multipage" / "manifest.json"
    descriptor_path = GENERATED / "descriptor" / "t_ran_layer_descriptor_v1_1.bin"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    binary, metadata = module.build_descriptor(manifest)
    parsed = module.parse_descriptor(binary)

    descriptor_path.parent.mkdir(parents=True, exist_ok=True)
    descriptor_path.write_bytes(binary)
    json_path = GENERATED / "descriptor" / "t_ran_layer_descriptor_v1_1.json"
    json_path.write_text(
        json.dumps(metadata, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    module.write_rtl_header(manifest)

    assert parsed["magic"] == "TRND"
    assert parsed["version"] == 1
    assert parsed["layer_count"] == len(manifest["layers"])
    return {
        "path": str(descriptor_path.relative_to(ROOT)),
        "bytes": len(binary),
        "layers": parsed["layer_count"],
        "crc": metadata["body_crc32"],
    }


def parse_seed_output(output: str, seed: int) -> dict:
    result = {
        "seed": seed,
        "passed": "RESULT V11_HARDENING_PASS" in output,
        "failure_lines": [
            line.strip() for line in output.splitlines() if line.startswith("FAIL")
        ],
    }
    m = re.search(
        r"V11_HARDENING seed=(\d+) cycles=(\d+) in=(\d+) out=(\d+) "
        r"bridge=(\d+) stall=(\d+)/(\d+) cfg_reject=(\d+) bias_reject=(\d+) "
        r"err_count=(\d+) first=(\d+) last=(\d+)",
        output,
    )
    if m:
        keys = [
            "seed", "cycles", "bytes_in", "bytes_out", "bridge_bytes",
            "max_stall_l1", "max_stall_l2", "cfg_rejected", "bias_rejected",
            "error_count", "first_error", "last_error",
        ]
        for key, value in zip(keys, m.groups()):
            result[key] = int(value)
    return result


def main() -> int:
    gen = run([sys.executable, str(ROOT / "scripts" / "generate_stream_multipage.py")])
    if gen.returncode != 0:
        print(gen.stdout)
        print(gen.stderr)
        return gen.returncode

    descriptor = validate_descriptor()

    cp = run([
        "iverilog", "-g2012", "-Wall", "-I", str(RTL), "-o", str(SIM),
        *(str(p) for p in SOURCES),
    ])
    if cp.returncode != 0:
        print(cp.stdout)
        print(cp.stderr)
        return cp.returncode

    mem_dir = (GENERATED / "stream_multipage").relative_to(ROOT).as_posix()
    seed_results = []
    for seed in SEEDS:
        sp = run(
            ["vvp", str(SIM), f"+MEM_DIR={mem_dir}", f"+SEED={seed}"],
            cwd=ROOT,
        )
        output = (sp.stdout + sp.stderr).strip()
        print(f"\n=== seed {seed} ===")
        print(output)
        parsed = parse_seed_output(output, seed)
        parsed["return_code"] = sp.returncode
        seed_results.append(parsed)
        if not parsed["passed"] or sp.returncode != 0:
            break

    passed = all(item["passed"] and item["return_code"] == 0 for item in seed_results)
    aggregate = {
        "version": "v1.1",
        "passed": passed,
        "descriptor": descriptor,
        "seeds": seed_results,
        "errors_injected": 2,
        "error_clears": 1,
        "soft_resets": 2,
        "random_backpressure": True,
        "mid_run_reset_recovery": True,
        "golden_mismatches": sum(
            len([line for line in item["failure_lines"] if "output" in line])
            for item in seed_results
        ),
    }
    (RESULTS / "v11_hardening_results.json").write_text(
        json.dumps(aggregate, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    if passed:
        print("\nALL_V11_HARDENING_CHECKS_PASS")
        return 0
    print("\nV11_HARDENING_FAILED")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
