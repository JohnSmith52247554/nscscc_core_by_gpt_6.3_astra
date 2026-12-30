#!/usr/bin/env python3
"""Profile dispatch during get_count() intervals without changing the scored model.

    script/profile_perf.py build
    script/profile_perf.py run stream_copy sha -j 2
    script/profile_perf.py report

The run defaults to one job. Omitting benchmark names on run tests all 20.
"""
import argparse
import csv
import json
from pathlib import Path
import re
import shutil
import sys
import subprocess

import sim

BASE = sim.TB
OUT = sim.BUILD / "sim-profile"


def setup():
    # The sampler and retirement task must share an event and an explicit
    # ordering. Instrument a local copy so normal simulations pay no overhead.
    hooks = [
        ("    // Observe committed", (BASE / "profile.svh").read_text() + "\n    // Observe committed"),
        ("        cycles++;", "        cycles++;\n        sample_issue();"),
        ("            if (timer_sum !=", "            finish_profile();\n            if (timer_sum !="),
    ]
    text = (BASE / "nscscc_tb.sv").read_text()
    for old, new in hooks:
        if text.count(old) != 1:
            raise ValueError("Profile hooks need updating for this TB")
        text = text.replace(old, new)
    sim.TB = OUT / "tb"
    sim.TB.mkdir(exist_ok=True, parents=True)
    (sim.TB / "nscscc_tb.sv").write_text(text)
    shutil.copy(BASE / "soc_debug_stubs.sv", sim.TB)


def collect(name, binary):
    data = json.loads((OUT / f"{name}.json").read_text())
    if data["binary"] != binary or data["image"] != sim.digest([sim.image_path(name)]):
        raise ValueError(f"Stale result for {name}")
    log = OUT / f"{name}.log"
    if any(data[k] != v for k, v in sim.parse_log(name, log).items()):
        raise ValueError(f"Mismatched log for {name}")
    entries = re.findall(r"^ISSUE (.+)$", log.read_text(errors="replace"), re.M)
    if len(entries) != 4:
        raise ValueError(f"Missing counters for {name}")
    counters = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", " ".join(entries))}
    return dict(bench=name, instructions=data["instructions"], cycles=data["cycles"],
                ipc=data["ipc"], **counters)


def report(binary, names):
    rows = [collect(n, binary) for n in names]
    if not rows:
        raise ValueError("No profiled test results")
    with (OUT / "profile.csv").open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=rows[0])
        writer.writeheader()
        writer.writerows(rows)
    lines = [
        "# Dispatch profile",
        "",
        "Each row covers only the CPU cycles in all get_count() windows combined.",
        "IPC is retired instructions per cycle. The next twelve columns partition cycles as percentages.",
        "Streaming counts two execution lanes with a checked loop branch and an optional direct jump.",
        "I-wait counts fetch stalls exposed by an empty queue. D-wait includes uncached MMIO.",
        "Empty covers the rest of front-end starvation including redirect recovery.",
        "RAW counts cycles with work queued but no issue. A redirect suppresses same-cycle issue.",
        "",
        "|Bench|IPC|Single|Dual|Triple|Streaming|Redirect|D-wait|I-wait|Mul/div|TLB|Control|Empty|RAW|",
        "|---|" + "---:|" * 13]
    for r in rows:
        keys = "single dual triple streaming redirect dbusy ibusy md tlb ctrl empty dep".split()
        summary = "|".join(f"{100 * r[k] / r['cycles']:.1f}" for k in keys)
        lines.append(f"|{r['bench']}|{r['ipc']:.3f}|{summary}|")
    lines.extend([
        "", "Wrong next PCs are counted among resolved branches, including jumps.",
        "I miss includes accepted speculative prefetches. D miss counts requested cache line fills.",
        "D-bus counts line reads sent to AXI after buffering and prefetching.",
        "UC is the uncached share of all measured cycles.",
        "",
        "|Bench|Wrong PC|Branches|Accuracy|I miss|D miss|Store miss|D-bus|Writeback|UC|",
        "|---|" + "---:|" * 9])
    for r in rows:
        acc = f"{100 - 100 * r['missed'] / r['branches']:.2f}%" if r["branches"] else "-"
        lines.append(f"|{r['bench']}|{r['missed']}|{r['branches']}|{acc}|{r['i_miss']}|"
                     f"{r['d_miss']}|{r['st_miss']}|{r['bus_reads']}|{r['wb']}|"
                     f"{100 * r['uncached'] / r['cycles']:.1f}%|")
    lines.extend([
        "", "Reasons for issuing only one instruction, in priority order, as a percentage of single issues.",
        "Serial includes multiply and divide. The final column counts full stalls among all RAW cycles.",
        "",
        "|Bench|Only one ready in queue|Serial|Branch first|Two memory ops|Other constraints|Load-related RAW|",
        "|---|" + "---:|" * 6])
    for r in rows:
        keys = "solo_queue solo_serial solo_branch solo_mem solo_dep".split()
        summary = "|".join(f"{100 * r[k] / max(1, r['single']):.1f}" for k in keys)
        lines.append(f"|{r['bench']}|{summary}|{r['ld_dep']}/{r['dep']}|")
    text = "\n".join(lines) + "\n"
    (OUT / "profile.md").write_text(text)
    print(text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["build", "run", "report"])
    parser.add_argument("benches", nargs="*")
    parser.add_argument("-j", "--jobs", type=int, choices=range(1, 5))
    args = parser.parse_args()
    valid = list(sim.reference())
    if len(set(args.benches)) != len(args.benches) or set(args.benches) - set(valid):
        parser.error("Expected distinct performance benchmark names")
    args.mode = "perf"
    args.no_delay = args.trace = args.axi = False
    args.trace_start = 0
    args.max_cycles = 400000000
    setup()
    if args.action == "build":
        args.jobs = args.jobs or 4
        sim.build(args, OUT)
        for name in valid:
            (OUT / f"{name}.json").unlink(missing_ok=True)
        return
    binary = sim.binary_id(OUT)
    if args.action == "run":
        names = args.benches or valid
        with sim.ThreadPoolExecutor(max_workers=args.jobs or 1) as pool:
            results = list(pool.map(lambda n: sim.run_one(args, OUT, n, binary), names))
        if not all(results):
            sys.exit(1)
    report(binary, args.benches or [n for n in valid if (OUT / f"{n}.json").is_file()])


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
