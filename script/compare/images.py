#!/usr/bin/env python3
"""Build one bare-metal LA32R image per workload and compiler setting, shared by both CPUs."""

import argparse
import hashlib
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sim

OUT = sim.BUILD / "compare"
TB = sim.TB / "compare"
RUNTIME = TB / "runtime"
BSP = sim.CHIP / "software/bsp"
PERF = sim.CHIP / "software/examples/nscscc_perf"
EMBENCH = OUT / "deps/embench"
EMBENCH_NAMES = ("edn", "huffbench", "matmult-int", "nsichneu", "picojpeg",
                 "sglib-combined", "slre", "statemate")
OPTS = ("O2", "O3", "Os")
PREFIX = "loongarch32r-linux-gnusf-"
CC = [PREFIX + "gcc", "-msoft-float", "-ffreestanding", "-fno-builtin",
      "-fno-pic", "-fno-pie", "-ffunction-sections", "-fdata-sections"]


def simulation_start(tmp):
    # nscscc_tb writes every word of the 1 MiB SRAM before releasing reset.
    # Past EOF each word is zero. Repeating that work uncached in start.S
    # makes large-array tests spend nearly all their time in startup.
    tb = (sim.TB / "nscscc_tb.sv").read_text()
    if "for (int i = 0; i < 262144; i++) begin\n            word = 0;\n            size = $fread(word, fd);" not in tb:
        raise ValueError("Recheck testbench SRAM zero initialization")
    start = (PERF / "start.S").read_text()
    begin = start.index("/* Clear bss section */")
    end = start.index("ori\t    $r12,$r0,0x19", begin)
    if "__bss_start" not in start[begin:end] or "_end" not in start[begin:end]:
        raise ValueError("Unexpected startup BSS clear sequence")
    src = tmp / "start.S"
    src.write_text(start[:begin] + start[end:])
    return src


def check_bss(elf):
    sections = subprocess.check_output([PREFIX + "objdump", "-h", elf], text=True)
    bounds = {}
    for line in sections.splitlines():
        fields = line.split()
        if len(fields) >= 4 and fields[1] in (".data", ".bss", ".stack"):
            size, addr = int(fields[2], 16), int(fields[3], 16)
            bounds[fields[1]] = (addr, addr + size)
    # Only the lower 512 KiB can hold file bytes. Verify that .data
    # relocation and the stack also leave the zero-initialized BSS intact.
    data, bss, stack = (bounds[name] for name in (".data", ".bss", ".stack"))
    if not (0x1c080000 <= data[0] <= data[1] <= bss[0] <= bss[1] <= stack[0]
            < stack[1] <= 0x1c100000):
        raise ValueError(f"Invalid SRAM regions in {elf}: {bounds}")


def runtime_objects(tmp):
    # Strict C11 keeps the hosted POSIX clock_gettime prototype out of the BSP.
    # Retain the competition image's unoptimized get_count -> timer load sequence.
    objects = []
    for src, extra in [
        (simulation_start(tmp), ["-O2", "-DCMP_FUNC=1"]),
        (BSP / "drivers/confreg_time.c", ["-O0", "-std=c11", "-Dasm=__asm__", "-DCPU_COUNT_PER_US=100"]),
        (PERF / "global_var.c", ["-O2"]),
        (RUNTIME / "main.c", ["-O2"]),
        (RUNTIME / "memory.c", ["-O2"]),
    ]:
        obj = tmp / (src.stem + ".o")
        subprocess.run([*CC, "-I", BSP / "include", "-I", PERF, *extra, "-c", src, "-o", obj], check=True)
        objects.append(obj)
    return objects


def workloads(suite):
    if suite != "embench":
        for src in sorted((TB / suite).glob("*.c")):
            yield src.stem, [src]
        return
    support = EMBENCH / "support"
    for name in EMBENCH_NAMES:
        # CPU_MHZ sets a fixed iteration multiplier in Embench 1.0. It is
        # deliberately unrelated to the simulated clock or the FPGA PLL.
        sources = sorted((EMBENCH / "src" / name).glob("*.c"))
        if not sources:
            raise FileNotFoundError(f"Missing Embench 1.0 source for {name} under {EMBENCH}")
        yield name, ["-DCPU_MHZ=1", "-I", support, RUNTIME / "embench.c",
                     support / "beebsc.c", *sources]


def build(name, opt, objects, sources):
    out = OUT / "images" / name / opt
    out.mkdir(parents=True, exist_ok=True)
    elf = out / "main.elf"
    image = out / "inst_data.bin"
    image.unlink(missing_ok=True)
    subprocess.run([*CC, "-" + opt, "-static", "-nostdlib", "-no-pie", *objects, *sources,
                    "-T", BSP / "env/separate.lds", "-Wl,--build-id=none,--gc-sections,--check-sections",
                    "-lgcc", "-o", elf], check=True)
    check_bss(elf)
    with (out / "test.s").open("w") as listing:
        subprocess.run([PREFIX + "objdump", "-d", elf], stdout=listing, check=True)
    subprocess.run([PREFIX + "objcopy", "-O", "binary", elf, image], check=True)
    try:
        data = image.read_bytes()
        if not 0 < len(data) <= 512 * 1024 or len(data) % 4:
            raise ValueError(f"Invalid linked image size {len(data)} for {image}")
        call_pc, timer_pc = sim.timer_pcs(image)
        if data[int(timer_pc, 16) - 0x1c000000:][:4] != bytes.fromhex("2c038028"):
            raise ValueError(f"Unexpected timer instruction for {image}")
    except Exception:
        image.unlink()
        raise
    print(f"{name} {opt} {len(data)} B  call={call_pc} timer={timer_pc}  "
          f"sha256={hashlib.sha256(data).hexdigest()}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--suite", choices=("micro", "apps", "embench", "all"), default="all")
    parser.add_argument("--opt", nargs="+", choices=OPTS, default=OPTS)
    args = parser.parse_args()
    suites = ("micro", "apps", "embench") if args.suite == "all" else (args.suite,)
    OUT.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=OUT) as temp:
        objects = runtime_objects(Path(temp))
        for suite in suites:
            if suite == "embench" and not (EMBENCH / "src").is_dir() and args.suite == "all":
                print(f"Skipped Embench 1.0, no sources in {EMBENCH}", file=sys.stderr)
                continue
            entries = list(workloads(suite))
            if not entries:
                parser.error(f"no benchmarks in {TB / suite}")
            for name, sources in entries:
                for opt in args.opt:
                    build(name, opt, objects, sources)


if __name__ == "__main__":
    main()
