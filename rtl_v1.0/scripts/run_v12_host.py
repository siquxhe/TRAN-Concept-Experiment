#!/usr/bin/env python3
"""Run T-RAN v1.2 host-integration tests and write JSON evidence."""

from __future__ import annotations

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
    RTL / "t_ran_external_byte_source.v",
    RTL / "t_ran_output_to_x_bridge.v",
    RTL / "t_ran_valid_ready_watchdog.v",
    RTL / "t_ran_output_streamer.v",
    RTL / "t_ran_accelerator.v",
    RTL / "tb_v12_host_driver.v",
]

CONFIGS = [
    {"wait_mode": "poll", "latency": 3},
    {"wait_mode": "irq", "latency": 7},
    {"wait_mode": "poll", "latency": 0},
]

SIM = RESULTS / "v12_host.vvp"


def run(cmd, cwd=None):
    return subprocess.run(cmd, text=True, capture_output=True, cwd=cwd, check=False)


def parse_output(output: str, config: dict) -> dict:
    result = {
        **config,
        "passed": "RESULT V12_HOST_PASS" in output,
        "failure_lines": [
            line.strip() for line in output.splitlines() if line.startswith("FAIL")
        ],
    }
    match = re.search(
        r"V12_HOST mode=(\S+) latency=(\d+) cycles=(\d+) in=(\d+) out=(\d+) "
        r"bridge=(\d+) stall=(\d+)/(\d+) crc_err=(\d+) irq_events=(\d+) "
        r"poll_events=(\d+)",
        output,
    )
    if match:
        keys = [
            "mode", "latency", "cycles", "bytes_in", "bytes_out",
            "bridge_bytes", "max_stall_l1", "max_stall_l2",
            "crc_errors_injected", "irq_events", "poll_events",
        ]
        for key, value in zip(keys, match.groups()):
            if key in ("mode",):
                result[key] = value
            else:
                result[key] = int(value)
    result["golden_mismatches"] = sum(
        1 for line in result["failure_lines"] if "output" in line
    )
    return result


def main() -> int:
    gen = run([sys.executable, str(ROOT / "scripts" / "generate_stream_multipage.py")])
    if gen.returncode != 0:
        print(gen.stdout)
        print(gen.stderr)
        return gen.returncode

    compile_result = run([
        "iverilog", "-g2012", "-Wall", "-I", str(RTL),
        "-o", str(SIM), *(str(p) for p in SOURCES),
    ])
    if compile_result.returncode != 0:
        print(compile_result.stdout)
        print(compile_result.stderr)
        return compile_result.returncode

    mem_dir = (GENERATED / "stream_multipage").relative_to(ROOT).as_posix()
    runs = []
    passed = True

    for config in CONFIGS:
        cp = run([
            "vvp", str(SIM),
            f"+MEM_DIR={mem_dir}",
            f"+WAIT_MODE={config['wait_mode']}",
            f"+X_LATENCY={config['latency']}",
        ], cwd=ROOT)
        output = (cp.stdout + cp.stderr).strip()
        print(f"\n=== {config['wait_mode']} latency={config['latency']} ===")
        print(output)
        parsed = parse_output(output, config)
        parsed["return_code"] = cp.returncode
        runs.append(parsed)
        if not parsed["passed"] or cp.returncode != 0:
            passed = False
            break

    # Import after execution so a standalone simulation failure still leaves
    # the generated host transaction API independently testable.
    sys.path.insert(0, str(ROOT / "scripts"))
    from t_ran_host import T_RANHost  # noqa: E402

    host = T_RANHost(mem_dir, wait_mode="poll", first_latency=3)
    host.set_irq_enable(0xF)
    host.load_bias1()
    host.load_bias2()
    host.load_w2()
    host.configure_normal()
    host.start()
    host.wait_completion()
    plan = host.build_plan()
    plan_path = RESULTS / "host_transactions.json"
    plan_path.write_text(
        json.dumps(plan, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    aggregate = {
        "version": "v1.2",
        "passed": passed,
        "mem_dir": mem_dir,
        "runs": runs,
        "crc_error_injection": True,
        "irq_mask_and_w1c": True,
        "poll_and_irq_completion": True,
        "configurable_first_latency": True,
        "host_plan": str(plan_path.relative_to(ROOT)),
        "expected": plan["expected"],
        "golden_mismatches": sum(item.get("golden_mismatches", 0) for item in runs),
    }
    (RESULTS / "v12_host_results.json").write_text(
        json.dumps(aggregate, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )

    if passed:
        print("\nALL_V12_HOST_CHECKS_PASS")
        return 0
    print("\nV12_HOST_FAILED")
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
