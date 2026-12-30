#!/usr/bin/env python3
"""Run NSCSCC images on the ChipLab competition SoC with Verilator."""

import argparse
import csv
import hashlib
import json
import math
import re
import statistics
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import perf_images

ROOT = Path(__file__).resolve().parents[1]
CHIP = ROOT / "chiplab"
SOC = CHIP / "chip/soc_demo/nscscc-team"
IP = CHIP / "IP"
BUILD = ROOT / "build"
TB = ROOT / "tb"
SRC = ROOT / "src"
CROSSBAR = BUILD / "vivado-crossbar/chip/soc_demo/nscscc-team/xilinx_ip/axi_crossbar_2x3/gen"
BIN = "Vnscscc_tb"
REFERENCE_MHZ = 33.333


def add_target_option(parser):
    parser.add_argument("--original-target", action="store_true",
                        help="Accept measured speedup >=8x instead of the default >10x. Report both.")


def metrics(ipc, ratio, mhz):
    """Use unrounded values for both decisions, regardless of the selected gate."""
    speedup = ratio * mhz / REFERENCE_MHZ
    return dict(reference_mhz=REFERENCE_MHZ, ipc=ipc, ipc_ratio=ratio, speedup=speedup,
                target_met=speedup > 10, required_mhz=10 * REFERENCE_MHZ / ratio,
                original_target_met=speedup >= 8, original_required_mhz=8 * REFERENCE_MHZ / ratio)


def print_means(ipc, ratio):
    print(f"20 benches, geometric mean IPC {ipc:.9f}, geometric mean IPC ratio {ratio:.9f}")
    print(f"Clock thresholds at this IPC ratio: >10x requires >{10 * REFERENCE_MHZ / ratio:.9f} MHz, "
          f">=8x requires >={8 * REFERENCE_MHZ / ratio:.9f} MHz")


def report_targets(summary, original_target=False, projected=False):
    current = "PASS" if summary["target_met"] else "FAIL"
    original = "PASS" if summary["original_target_met"] else "FAIL"
    label = "Projected" if projected else "Measured"
    print(f"{label} speedup {summary['speedup']:.9f}x, >10x {current}, >=8x {original}")
    if projected:
        print("Timing unverified. Projections do not qualify as a measured result.")
        return
    gate = ">=8x" if original_target else ">10x"
    print(f"Selected acceptance threshold {gate}")
    if not summary["original_target_met" if original_target else "target_met"]:
        raise ValueError(f"Measured speedup does not meet {gate}")


def reference(stock=False):
    path = ROOT / ("reports/stock/ref.csv" if stock else "ref.csv")
    with path.open(newline="") as stream:
        rows = csv.reader(stream)
        if [key.strip() for key in next(rows)] != ["bench", "ipc"]:
            raise ValueError("Expected bench,ipc in ref.csv")
        ipc = {}
        for name, value in rows:
            if name in ipc or not 0 < float(value) < math.inf:
                raise ValueError(f"Invalid or duplicate reference: {name}")
            ipc[name] = float(value)
    if len(ipc) != 20:
        raise ValueError("Expected 20 distinct benchmarks")
    return ipc


def image_path(name, stock=False):
    examples = CHIP / "software/examples"
    if name == "func":
        return examples / "nscscc_func/obj/main.bin"
    if not stock:
        return perf_images.image_path(name)
    return examples / "nscscc_perf/obj" / name / "inst_data.bin"


def timer_pcs(image):
    """Find the get_count call and the MMIO load it invokes, checking both against the image."""
    listing = image.with_name("test.s").read_text(errors="replace")
    program = image.read_bytes()

    def locate(symbol, instruction):
        body = listing.partition(f"<{symbol}>:")[2]
        body = re.split(r"^[a-f0-9]+ <[^>]+>:", body, maxsplit=1, flags=re.M)[0]
        matches = re.findall(r"^([a-f0-9]+):\s+([a-f0-9]{8})\s+" + instruction, body, re.M)
        if len(matches) != 1:
            raise ValueError(f"Cannot identify timer operation in {symbol} for {image}")
        pc, word = matches[0]
        offset = int(pc, 16) - 0x1c000000
        if program[offset:offset+4] != bytes.fromhex(word)[::-1]:
            raise ValueError("Image and disassembly disagree")
        return pc

    return (locate("get_count", r"bl\s+.*<get_confreg_clock_count>"),
            locate("get_confreg_clock_count", r"ld\.w\s+\$r12,\$r25,0$"))


def allbench_switch(name):
    # The linked image dispatches shell1..shell20 on inverted switch bits 4:0.
    makefile = (CHIP / "software/examples/nscscc_perf/Makefile").read_text()
    match = re.search(rf"^{re.escape(name)}: AFLAGS\+=-DCMP_FUNC=(\d+)$", makefile, re.M)
    if not match or not 1 <= int(match[1]) <= 20:
        raise ValueError(f"Could not determine allbench switch for {name}")
    return 0xff ^ int(match[1])


def digest(files):
    h = hashlib.sha256()
    for path in sorted(files):
        h.update(path.name.encode())
        h.update(hashlib.sha256(path.read_bytes()).digest())
    return h.hexdigest()


def rtl_sources():
    return sorted(SRC.glob("*.sv"))


def source_id():
    return digest([*rtl_sources(), *SRC.glob("*.svh"), *SRC.glob("*.vh"),
                   TB / "nscscc_tb.sv", TB / "soc_debug_stubs.sv", SOC / "soc_config.vh"])


def build(args, out):
    out.mkdir(parents=True, exist_ok=True)
    manifest = out / "build.json"
    manifest.unlink(missing_ok=True)
    wrapper = CROSSBAR / "sim/axi_crossbar_2x3.v"
    if not wrapper.is_file():
        subprocess.run([ROOT / "script/vivado.sh", "crossbar"], cwd=ROOT, check=True)
    # Put this mode's configuration first on the include path, leaving ChipLab untouched.
    config = (SOC / "soc_config.vh").read_text()
    if args.mode == "func":
        config = config.replace("// `define RUN_FUNC_TEST", "`define RUN_FUNC_TEST")
        config = config.replace("\n`define RUN_PERF_TEST", "\n// `define RUN_PERF_TEST")
    elif args.no_delay:
        config = config.replace("// `define RUN_PERF_NO_DELAY", "`define RUN_PERF_NO_DELAY")
    defines = re.findall(r"^\s*`define\s+(RUN_\w+)", config, re.M)
    expected = [f"RUN_{args.mode.upper()}_TEST"]
    if args.no_delay:
        expected.append("RUN_PERF_NO_DELAY")
    if defines != expected:
        raise ValueError(f"Unexpected configuration: {defines}")
    (out / "soc_config.vh").write_text(config)
    uart = IP / "APB_DEV/URT"
    includes = [out, SRC, SOC, uart, *(p.parent for p in CROSSBAR.glob("gen/*/hdl/*.vh"))]
    files = [
        *rtl_sources(), TB / "nscscc_tb.sv", TB / "soc_debug_stubs.sv",
        SOC / "soc_top.v", *sorted((SOC / "AMBA").glob("*.v")), SOC / "uart_debug/rst_sync.v",
        SOC / "CONFREG/confreg.v", SOC / "ram_wrap/axi_wrap_ram.v", SOC / "ram_wrap/fpga_sram_dp.v",
        *sorted(uart.glob("*.v")), IP / "APB_DEV/apb_dev_top_no_nand.v", IP / "APB_DEV/apb_mux2.v",
        IP / "AMBA/axi2apb.v", IP / "AXI_SRAM_BRIDGE/soc_axi_sram_bridge.v", wrapper,
        *sorted(CROSSBAR.glob("gen/*/hdl/*_vl_rfs.v")),
        *sorted(CROSSBAR.glob("gen/*/simulation/fifo_generator_vlog_beh.v")),
    ]
    cmd = ["verilator", "--binary", "--timing", "--timescale", "1ns/1ps",
           "-j", str(args.jobs), "--top-module", "nscscc_tb", "--Mdir", out,
           "-Wno-fatal", "-Wno-PINMISSING", "-Wno-MISINDENT",
           *(f"-I{path}" for path in includes), *files]
    src_id = source_id()
    log = out / "compile.log"
    print(f"Building {args.mode} {defines} (log: {log})", flush=True)
    with log.open("w") as stream:
        result = subprocess.run(cmd, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT)
    if result.returncode:
        text = log.read_text(errors="replace")
        errors = [line for line in text.splitlines() if "%Error" in line or "error:" in line]
        raise ValueError("\n".join(errors[:15]) or text[-2000:])
    manifest.write_text(json.dumps({"source": src_id, "defines": defines,
                                    "binary": digest([out / BIN])}, indent=2) + "\n")


def program_counts(name, text):
    """Read the two values printed by the benchmark, independent of the simulator."""
    result = {}
    label = {"my_memcmp": "memcmp", "stringsearch": "string search"}.get(name, name.replace("_", " "))
    if f"{label} PASS!" not in text:
        raise ValueError(f"Missing {label} PASS!")
    for clock in ("SoC", "CPU"):
        match = re.search(rf"{label}: Total Count\({clock} count\) = 0x([0-9a-fA-F]+)", text)
        if not match or not int(match[1], 16):
            raise ValueError(f"Missing or zero {clock} count")
        result[clock.lower() + "_count"] = int(match[1], 16)
    return result


def parse_log(name, log, stock=False):
    text = log.read_text(errors="replace")
    rows = re.findall(r"^RESULT (.*)$", text, re.M)
    if len(rows) != 1 or re.search(r"ERRO[RE]|%Fatal|FAIL", text, re.I):
        raise ValueError("Incomplete result or test reported an error")
    result = {key: int(value) for key, value in re.findall(r"(\w+)=(\d+)", rows[0])}
    if name == "func":
        if list(map(int, re.findall(r"Number 8'd(\d+) Functional Test Point PASS", text))) != list(range(1, 59)):
            raise ValueError("Expected 58 consecutive functional test passes")
        return result
    result.update(program_counts(name, text))
    expected = (57 if name == "stringsearch" else 1) if stock else perf_images.segments(name)
    if result["segments"] != expected:
        raise ValueError(f"Expected {expected} get_count() intervals for {name}")
    if not 0 < result["instructions"] <= 4 * result["cycles"]:
        raise ValueError("Invalid retirement counters")
    result["ipc"] = result["instructions"] / result["cycles"]
    return result


def run_one(args, out, name, binary):
    combined = args.mode == "allbench"
    image = image_path("allbench" if combined else name)
    cmd = [out / BIN, f"+image={image}", f"+max_cycles={args.max_cycles}", f"+trace_start={args.trace_start}"]
    if args.mode != "func":
        call_pc, timer_pc = timer_pcs(image)
        cmd.extend([f"+call_pc={call_pc}", f"+timer_pc={timer_pc}"])
    if combined:
        out = out / "allbench"
        out.mkdir(exist_ok=True)
        cmd.append(f"+switch={allbench_switch(name):02x}")
    if args.trace:
        cmd.append(f"+trace={out / (name + '.trace')}")
    if args.axi:
        cmd.append(f"+axi={out / (name + '.axi')}")
    record = out / f"{name}.json"
    record.unlink(missing_ok=True)
    log = out / f"{name}.log"
    with log.open("w") as stream:
        rc = subprocess.run(cmd, stdout=stream, stderr=subprocess.STDOUT, cwd=out).returncode
    try:
        if rc:
            raise ValueError(f"simulator exited {rc}")
        data = parse_log(name, log)
    except ValueError as exc:
        print(f"{name} FAIL ({exc}) {log}", flush=True)
        return False
    data.update(binary=binary, image=digest([image]))
    record.write_text(json.dumps(data, indent=2) + "\n")
    perf = f" IPC={data['ipc']:.6f} cycles={data['cycles']}" if args.mode != "func" else " 58/58"
    print(f"{args.mode}/{name} PASS{perf} total_cycles={data['total_cycles']}", flush=True)
    return True


def binary_id(out):
    manifest = out / "build.json"
    if not manifest.exists():
        raise ValueError(f"Build {out.name} first")
    meta = json.loads(manifest.read_text())
    if meta["source"] != source_id() or meta["binary"] != digest([out / BIN]):
        raise ValueError("RTL, TB or simulator changed, rebuild before running or scoring")
    return meta["binary"]


def pll_parameters(work):
    """Read the parameters used by the generated PLLE2_ADV primitive."""
    wrapper = work / SOC.relative_to(CHIP) / "xilinx_ip/clk_pll/gen/clk_pll_clk_wiz.v"
    text = wrapper.read_text()
    names = ("CLKIN1_PERIOD", "DIVCLK_DIVIDE", "CLKFBOUT_MULT", "CLKOUT0_DIVIDE", "CLKOUT1_DIVIDE")
    result = {}
    for name in names:
        values = re.findall(rf"^\s*\.{name}\s*\(\s*([0-9.]+)\s*\)", text, re.M)
        if len(values) != 1:
            raise ValueError(f"Missing or ambiguous PLL parameter {name}")
        result[name] = float(values[0]) if name == "CLKIN1_PERIOD" else int(values[0])
    return result


def pll_clock(params, timing):
    """Keep the divider ratio exact until the last step. Reports round periods to ps."""
    if params["CLKIN1_PERIOD"] != 10 or not all(
            type(params[k]) is int and params[k] > 0
            for k in ("DIVCLK_DIVIDE", "CLKFBOUT_MULT", "CLKOUT0_DIVIDE", "CLKOUT1_DIVIDE")):
        raise ValueError("Invalid clock input or PLL dividers")
    vco = 1000 / params["CLKIN1_PERIOD"] * params["CLKFBOUT_MULT"] / params["DIVCLK_DIVIDE"]
    cpu = vco / params["CLKOUT0_DIVIDE"]
    if (vco / params["CLKOUT1_DIVIDE"] != 100 or float(timing["sys_period_ns"]) != 10
            or abs(1000 / cpu - float(timing["cpu_period_ns"])) > 0.00050001):
        raise ValueError("PLL clock disagrees with routed clock periods")
    return cpu


def implementation_clock(path):
    with path.open(newline="") as stream:
        row, = csv.DictReader(stream)
    mhz = float(row["cpu_mhz"])
    wns = float(row["wns_ns"])
    whs = float(row["whs_ns"])
    if not (0 < wns < math.inf and 0 <= whs < math.inf):
        raise ValueError(f"Timing failed: WNS {wns} ns, WHS {whs} ns")
    if (float(row["sys_period_ns"]) != 10 or not 0 < mhz < math.inf or
            not math.isclose(mhz * float(row["cpu_period_ns"]), 1000, rel_tol=1e-6)):
        raise ValueError("Invalid implementation clocks")
    # Cross-check the staged Vivado files against the tested RTL and configuration.
    staged = path.parent / "IP/myCPU"
    for pattern in ("*.sv", "*.svh", "*.vh"):
        if digest(SRC.glob(pattern)) != digest(staged.glob(pattern)):
            raise ValueError(f"Implementation and simulation RTL disagree: {pattern}")
    if (path.parent / SOC.relative_to(CHIP) / "soc_config.vh").read_bytes() != (SOC / "soc_config.vh").read_bytes():
        raise ValueError("Wrong SoC configuration in implementation")
    run = path.parent / "fpga/nscscc-team/run_vivado"
    bit = run / "project/loongson.runs/impl_1/soc_top.bit"
    if not bit.is_file() or not bit.stat().st_size:
        raise ValueError("Implementation has no bitstream")
    summary = (run / "timing_summary.rpt").read_text(errors="replace")
    timing = re.search(r"^\s*WNS\(ns\).*\n.*\n\s*(.*)", summary, re.M)
    if not timing or "All user specified timing constraints are met." not in summary:
        raise ValueError("Timing summary failed")
    fields = timing[1].split()
    if float(fields[0]) != wns or float(fields[4]) != whs:
        raise ValueError("Timing summary does not match timing.csv")
    actual = pll_clock(pll_parameters(path.parent), row)
    print(f"Implemented CPU {actual:.9f} MHz (PLL), WNS {wns} ns, WHS {whs} ns")
    return actual


def score(args, out):
    binary = binary_id(out)
    if (json.loads((out / "build.json").read_text())["defines"] != ["RUN_PERF_TEST"] or
            (out / "soc_config.vh").read_bytes() != (SOC / "soc_config.vh").read_bytes()):
        raise ValueError("Only the default delayed competition SRAM can be scored")
    rows = []
    for name, ipc in reference().items():
        data = json.loads((out / f"{name}.json").read_text())
        if data["binary"] != binary or data["image"] != digest([image_path(name)]):
            raise ValueError(f"Stale results for {name}, rerun")
        if any(data[k] != v for k, v in parse_log(name, out / f"{name}.log").items()):
            raise ValueError(f"Result disagrees with raw simulator log for {name}")
        rows.append([name, data["instructions"], data["cycles"], data["ipc"], ipc, data["ipc"]/ipc])
    with (out / "ipc.csv").open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["bench", "instructions", "cycles", "ipc", "ref_ipc", "ratio"])
        writer.writerows(rows)
    ipc = statistics.geometric_mean(row[3] for row in rows)
    ratio = statistics.geometric_mean(row[-1] for row in rows)
    print_means(ipc, ratio)
    if args.mhz is not None:
        if not 0 < args.mhz < math.inf:
            raise ValueError("Invalid MHz")
        print(f"Assumed CPU clock {args.mhz} MHz")
        report_targets(metrics(ipc, ratio, args.mhz), projected=True)
    if args.timing is not None:
        actual = implementation_clock(args.timing)
        report_targets(metrics(ipc, ratio, actual), args.original_target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    for action in ("build", "run"):
        command = commands.add_parser(action)
        command.add_argument("mode", choices=["func", "perf", "allbench"] if action == "run" else ["func", "perf"])
        command.add_argument("-j", "--jobs", type=int, choices=range(1, 5), default=4)
        command.add_argument("--no-delay", action="store_true", help="debug perf only, excluded from score")
        if action == "run":
            command.add_argument("benches", nargs="*", help="perf names, default all 20")
            command.add_argument("--max-cycles", type=int, default=400000000)
            command.add_argument("--trace", action="store_true", help="save retirement trace")
            command.add_argument("--axi", action="store_true", help="log AXI handshakes")
            command.add_argument("--trace-start", type=int, default=0)
    report = commands.add_parser("score")
    add_target_option(report)
    clock = report.add_mutually_exclusive_group()
    clock.add_argument("--mhz", type=float, help="projected clock speed in MHz")
    clock.add_argument("--timing", type=Path, help="timing.csv from script/vivado.sh impl")
    args = parser.parse_args()
    if args.action == "score":
        score(args, BUILD / "sim-perf")
        return
    if args.mode == "func" and args.no_delay:
        parser.error("--no-delay is only available for perf")
    mode = "perf" if args.mode == "allbench" else args.mode
    out = BUILD / ("sim-" + mode + ("-fast" if args.no_delay else ""))
    if args.action == "build":
        build(args, out)
        return
    if args.max_cycles < 1 or args.trace_start < 0:
        parser.error("max-cycles must be positive and trace-start nonnegative")
    valid = ["func"] if args.mode == "func" else list(reference())
    names = args.benches or valid
    if len(set(names)) != len(names) or set(names) - set(valid):
        parser.error(f"Expected distinct benchmarks in {valid}")
    binary = binary_id(out)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        ok = list(pool.map(lambda name: run_one(args, out, name, binary), names))
    if not all(ok):
        sys.exit(1)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
