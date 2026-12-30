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

from evidence import check, check_xsim, loop_results, openla500_reference, pipeline_results, read, rtl_hashes, sha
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
    if "pll" in summary or "pll_mhz" in summary:
        primary = re.search(r"^clk\s+([.0-9]+)\s", clocks, re.M)
        check(primary and float(primary[1]) == summary["pll"]["CLKIN1_PERIOD"], "Bad PLL input")
        mhz = sim.pll_clock(summary["pll"], timing)
        check(math.isclose(mhz, summary["pll_mhz"]), "PLL frequency mismatch")
    print(f"CPU {mhz:.6f} MHz, WNS {values[0]} ns, WHS {values[4]} ns")
    return mhz


def verify_counts(summary, reference_counts):
    ref = sim.reference()
    ipc = rows("ipc.csv")
    check(summary["workload"] == "round20" and summary["perf"] == len(ref), "Wrong perf workload")
    parts = re.split(r"^=== (\w+) ===\n", read(REPORTS / "perf.txt"), flags=re.M)
    check(parts[1::2] == list(ref) == [r["bench"] for r in ipc], "Wrong benchmark set")
    ratios, measured, counts = [], [], {}
    for row, text in zip(ipc, parts[2::2]):
        name = row["bench"]
        counts[name] = sim.program_counts(name, text)
        result, = re.findall(r"^RESULT segments=([0-9]+) instructions=(\d+) cycles=(\d+) ", text, re.M)
        segments, retired, cycles = map(int, result)
        check(segments == sim.perf_images.segments(name) and 0 < retired <= 4 * cycles and
              (retired, cycles) == (int(row["instructions"]), int(row["cycles"])),
              f"Bad retirement counts for {name}")
        if reference_counts:
            check(int(row["rounds"]) == sim.perf_images.rounds(name) and int(row["segments"]) == segments
                  and (retired, int(row["open_cycles"])) == reference_counts[name],
                  f"Bad paired counts for {name}")
        ratio = (retired / cycles) / ref[name]
        check(float(row["ref_ipc"]) == ref[name] and math.isclose(ratio, float(row["ratio"]))
              and math.isclose(retired / cycles, float(row["ipc"])), f"Bad IPC for {name}")
        ratios.append(ratio)
        measured.append(retired / cycles)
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
    return statistics.geometric_mean(measured), statistics.geometric_mean(ratios)


def verify_coverage(summary, legacy):
    pipeline = REPORTS / "pipeline.txt"
    loops = REPORTS / "loop-buffer.txt"
    if pipeline.exists() or "coverage" in summary or "pipeline_seeds" in summary:
        actual = pipeline_results(read(pipeline), legacy=legacy)
        check(all(summary[k] == v for k, v in actual.items()), "Pipeline coverage mismatch")
        triples = actual["coverage"].get("triples")
        print(f"Pipeline passed {len(actual['pipeline_seeds'])} seeds, "
              f"{actual['pipeline_retired']:,} retirements"
              + (f", {triples:,} third-slot retirements" if triples is not None else ""))
    if loops.exists() or "loop_buffer" in summary or "loop_coverage" in summary:
        actual = loop_results(read(loops))
        check(all(summary[k] == v for k, v in actual.items()), "Loop buffer coverage mismatch")
        print(f"Loop buffer passed {actual['loop_buffer']}/33 cases.")


def verify_summary(summary, measured, legacy):
    expected = measured.copy()
    if legacy:
        # Older archives used these two fields for the original >=8x threshold.
        expected["required_mhz"] = expected.pop("original_required_mhz")
        expected["target_met"] = expected.pop("original_target_met")
    for field, value in expected.items():
        if type(value) is bool:
            same = summary[field] is value
        elif field == "reference_mhz":
            same = summary[field] == value
        else:
            same = math.isclose(summary[field], value)
        check(same, f"Inconsistent score field {field}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--require-bit", action="store_true", help="Fail if the bitstream is absent")
    sim.add_target_option(parser)
    args = parser.parse_args()
    summary = json.loads(read(REPORTS / "score.json"))
    verify_sources(summary, args.require_bit)
    reference_counts = {}
    if "reference" in summary or (REPORTS / "openla500.zip").exists():
        reference = openla500_reference(REPORTS, reference_counts)
        check(reference == summary.get("reference") and reference["chiplab"] == summary["chip"],
              "Reference provenance mismatch")
        print(f"OpenLA500 {reference['commit'][:7]} passed 58 checks and 20 paired tests, "
              f"geometric mean IPC {reference['ipc']:.9f}")
    mhz = verify_timing(summary)
    ipc, ratio = verify_counts(summary, reference_counts)
    legacy = "original_target_met" not in summary and "original_required_mhz" not in summary
    measured = sim.metrics(ipc, ratio, mhz)
    verify_summary(summary, measured, legacy)
    verify_coverage(summary, legacy)
    sim.print_means(ipc, ratio)
    sim.report_targets(measured, args.original_target)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, OSError, ValueError, tarfile.TarError) as exc:
        sys.exit(f"Verification failed. {exc}")
