#!/usr/bin/env python3
"""Verify the combined allbench binary using one shared post-initialization snapshot.

Build the standard simulator first with script/sim.py build perf. This optional
Linux-only accelerator checks functional results only, never the scored IPC.
Use script/sim.py run allbench for independent cold starts.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import sim

MODEL = sim.BUILD / "sim-perf"
OUT = sim.BUILD / "sim-allbench"
RUNNER = OUT / "driver"
IMAGE = sim.image_path("allbench")
MANIFEST = OUT / "cases.json"


def compile_driver():
    # Link the same model archive with an alternate main. The archive's generated
    # main is in its own translation unit and therefore won't be selected.
    makefile = (MODEL / f"{sim.BIN}.mk").read_text()
    root = re.search(r"^VERILATOR_ROOT\s*=\s*(.*)$", makefile, re.M)
    if not root:
        raise ValueError("Cannot locate Verilator include path")
    headers = Path(root[1]) / "include"
    subprocess.run(["g++", "-std=c++20", "-O2", "-DVL_TIME_CONTEXT",
                    f"-I{headers}", f"-I{headers / 'vltstd'}", f"-I{MODEL}",
                    sim.TB / "allbench.cpp", MODEL / "verilated.o",
                    MODEL / "verilated_threads.o", MODEL / "verilated_timing.o",
                    MODEL / f"{sim.BIN}__ALL.a", "-pthread", "-latomic", "-o", RUNNER], check=True)


def verify():
    cases = json.loads(MANIFEST.read_text())
    failed = []
    for name in cases["names"]:
        try:
            result = sim.parse_log(name, OUT / f"{name}.log")
            print(f"allbench/{name} PASS total_cycles={result['total_cycles']}")
        except (ValueError, OSError) as exc:
            print(f"allbench/{name} FAIL ({exc})")
            failed.append(name)
    if failed:
        raise ValueError(f"Failed benchmarks: {failed}")
    print(f"allbench: {len(cases['names'])} switch settings passed, excluded from score")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("benches", nargs="*", help="default all 20")
    parser.add_argument("-j", "--jobs", type=int, choices=[1, 2], default=2,
                        help="concurrent children, plus one idle checkpoint parent")
    parser.add_argument("--max-cycles", type=int, default=400000000)
    parser.add_argument("--build-only", action="store_true", help="link the driver without simulation")
    parser.add_argument("--verify", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.verify:
        verify()
        return
    valid = list(sim.reference())
    names = args.benches or valid
    if len(set(names)) != len(names) or set(names) - set(valid) or args.max_cycles < 1:
        parser.error("Expected unique benchmark names and a positive cycle limit")
    # Reject an unfamiliar startup sequence. The snapshot must precede the
    # first read of SWITCH_ADDR and follow data relocation and BSS clearing.
    image = IMAGE.read_bytes()
    if (image[0x1b8:0x1cc] != bytes.fromhex("0c6480032c0006040320001c6300b90200c40150")
            or image[0x3dc:0x3f0] != bytes.fromhex("ec5f7f158c8181038c0180288c7d40038c7dc003")):
        raise ValueError("Unexpected startup, use script/sim.py run allbench")
    call, timer = sim.timer_pcs(IMAGE)
    binary = sim.binary_id(MODEL)
    OUT.mkdir(parents=True, exist_ok=True)
    compile_driver()
    if args.build_only:
        return
    switches = {name: sim.allbench_switch(name) for name in names}
    for name in names:
        (OUT / f"{name}.log").unlink(missing_ok=True)
    MANIFEST.write_text(json.dumps(dict(names=names, binary=binary, switches=switches,
                                        image=sim.digest([IMAGE])), indent=2) + "\n")
    cases = [item for name, value in switches.items() for item in (name, str(value))]
    os.chdir(OUT)
    os.execv(RUNNER, [RUNNER, sys.executable, Path(__file__).resolve(), str(args.jobs), str(len(names)),
                      *cases, f"+image={IMAGE}", f"+max_cycles={args.max_cycles}",
                      f"+call_pc={call}", f"+timer_pc={timer}"])


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
