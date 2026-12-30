#!/usr/bin/env python3
"""Recompute the score from the archived Verilator logs and Vivado reports."""
import argparse
import csv
import hashlib
import json
import math
import re
import statistics
import sys
import tarfile

from evidence import check, check_xsim, read, rtl_hashes, sha
import sim


REPORTS = sim.ROOT / "reports"


def rows(name):
    with (REPORTS / name).open(newline="") as stream:
        return list(csv.DictReader(stream))


def verify_sources(summary, require_bit):
    check(rtl_hashes() == summary["rtl_sha256"], "RTL differs from the implementation")
    bit = sim.BUILD / "release/soc_top.bit"
    checked = set()
    for line in read(REPORTS / "manifest.sha256").splitlines():
        digest, name = line.split(maxsplit=1)
        path = (sim.ROOT / name).resolve()
        check(sim.ROOT in path.parents and path not in checked, f"Invalid manifest path {name}")
        checked.add(path)
        if path == bit:
            check(digest == summary["bitstream_sha256"], "Bitstream digest mismatch")
            if not bit.exists() and not require_bit:
                print("Bitstream absent. Only sources and reports will be checked.")
                continue
        check(sha(path) == digest, f"Digest mismatch for {name}")
    check({bit, sim.ROOT / "ref.csv", *sim.rtl_sources()} <= checked, "Incomplete manifest")
    if bit.exists():
        print(f"Bitstream SHA-256 {summary['bitstream_sha256']}")


def verify_timing(summary):
    timing, = rows("timing.csv")
    check(summary["clock"] == timing, "Clock summary mismatch")
    clocks = read(REPORTS / "clocks.rpt")
    for name in ("sys", "cpu"):
        clk = re.search(rf"^{name}_clk\s+([.0-9]+)\s", clocks, re.M)
        check(clk and clk[1] == timing[name + "_period_ns"], f"Bad {name} period")
    check(float(timing["sys_period_ns"]) == 10, "System clock differs from 100 MHz")
    report = read(REPORTS / "timing_summary.rpt")
    section = re.search(r"^\s*WNS\(ns\).*\n.*\n\s*(.*)", report, re.M)
    values = section[1].split() if section else []
    check(len(values) >= 8 and values[0] == timing["wns_ns"] and values[4] == timing["whs_ns"]
          and float(values[0]) > 0 and float(values[4]) >= 0 and values[2] == values[6] == "0"
          and "All user specified timing constraints are met." in report, "Timing failed")
    check(re.search(r"nets with routing errors[. ]+:\s+0\s+:", read(REPORTS / "route_status.rpt")),
          "Routing failed")
    mhz = 1000 / float(timing["cpu_period_ns"])
    check(math.isclose(mhz, float(timing["cpu_mhz"])), "CPU frequency mismatch")
    print(f"CPU {mhz:.6f} MHz, WNS {values[0]} ns, WHS {values[4]} ns")
    return mhz


def verify_counts(summary):
    ref = sim.reference()
    ipc = rows("ipc.csv")
    parts = re.split(r"^=== (\w+) ===\n", read(REPORTS / "perf.txt"), flags=re.M)
    check(parts[1::2] == list(ref) == [r["bench"] for r in ipc], "Wrong benchmark set")
    ratios, counts = [], {}
    for row, text in zip(ipc, parts[2::2]):
        name = row["bench"]
        counts[name] = sim.program_counts(name, text)
        result, = re.findall(r"^RESULT segments=([0-9]+) instructions=(\d+) cycles=(\d+) ", text, re.M)
        segments, retired, cycles = map(int, result)
        check(segments == (57 if name == "stringsearch" else 1) and cycles > 0 and retired > 0 and
              (retired, cycles) == (int(row["instructions"]), int(row["cycles"])),
              f"Bad retirement counts for {name}")
        ratio = (retired / cycles) / ref[name]
        check(float(row["ref_ipc"]) == ref[name] and math.isclose(ratio, float(row["ratio"]))
              and math.isclose(retired / cycles, float(row["ipc"])), f"Bad IPC for {name}")
        ratios.append(ratio)
    if "xsim_perf" in summary:
        table = rows("xsim-perf.csv")
        check([row["bench"] for row in table] == list(ref), "Wrong XSim benchmark set")
        check(summary["xsim_perf"] == summary["xsim_counts_equal"] == len(table),
              "Inconsistent XSim summary")
        with tarfile.open(REPORTS / "xsim-perf.tar.gz") as logs:
            check(len(logs.getnames()) == len(ref), "Wrong number of XSim logs")
            for row in table:
                name = row["bench"]
                raw = logs.extractfile(name + ".log").read()
                check(hashlib.sha256(raw).hexdigest() == row["xsim_log_sha256"], f"Bad log for {name}")
                text = raw.decode(errors="replace")
                check_xsim(text, name)
                actual = sim.program_counts(name, text)
                for clock in ("cpu", "soc"):
                    check(int(row["xsim_" + clock]) == int(row["verilator_" + clock])
                          == actual[clock + "_count"] == counts[name][clock + "_count"],
                          f"{clock} counters disagree for {name}")
        print(f"Verilator and XSim agree on all {len(table)} CPU and SoC count pairs.")
    return statistics.geometric_mean(ratios)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-bit", action="store_true", help="Fail if the bitstream is absent")
    args = parser.parse_args()
    summary = json.loads(read(REPORTS / "score.json"))
    verify_sources(summary, args.require_bit)
    mhz = verify_timing(summary)
    ratio = verify_counts(summary)
    score = ratio * mhz / 33.333
    check(math.isclose(ratio, summary["ipc_ratio"]) and math.isclose(score, summary["speedup"])
          and summary["reference_mhz"] == 33.333 and summary["target_met"] == (score >= 8),
          "Inconsistent score summary")
    print(f"IPC ratio {ratio:.9f}, speedup {score:.9f}x")
    check(score >= 8, "Below 8x")


if __name__ == "__main__":
    try:
        main()
    except (KeyError, OSError, ValueError, tarfile.TarError) as exc:
        sys.exit(f"Verification failed. {exc}")
