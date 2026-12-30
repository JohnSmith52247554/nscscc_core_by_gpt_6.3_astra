#!/usr/bin/env python3
"""Verify that all results describe this RTL and collect reproducible evidence."""
import argparse
import csv
import hashlib
import json
import re
import shutil
import statistics
import subprocess
import sys
import tarfile
import zipfile
from pathlib import Path

import sim


def check(condition, message):
    if not condition:
        raise ValueError(message)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def read(path):
    return path.read_text(errors="replace")


def rtl_hashes():
    return {p.name: sha(p) for p in sim.rtl_sources()}


def openla500_reference(out, reference_counts=None):
    """Verify the default-SRAM reference from paired raw simulations, even offline."""
    ref = sim.reference()
    images = json.loads(sim.perf_images.MANIFEST.read_bytes())
    check(tuple(ref) == sim.perf_images.BENCHES and images['defines'] == sim.perf_images.DEFINES
          and sha(sim.perf_images.ARCHIVE) == images['archive_sha256'], 'Wrong benchmark images')
    path = out / 'openla500.zip'
    with zipfile.ZipFile(path) as archive:
        root = zipfile.Path(archive)
        meta = json.loads((root / 'config.json').read_text())
        check(meta['cpu'] == 'openla500' and meta['mode'] == 'default'
              and meta['workload'] == 'round20' and meta['chiplab'] == images['chiplab']
              and meta['images'] == {n: images['images'][n]['sha256'] for n in ref}
              and meta['defines'] == ['RUN_PERF_TEST']
              and meta['commit'] == 'aa3bde1f3e720e71c2c78d6b81930d797b810149',
              'Wrong reference model or SRAM configuration')
        sim.parse_log('func',root/'func.log')
        for name, ipc in ref.items():
            counts = []
            for cpu in ('openla500','ours'):
                log = root / cpu / (name+'.log')
                result = sim.parse_log(name,log)
                bus, = re.findall(r'^BUS path=(\d+) soc_ticks=(\d+) ',read(log),re.M)
                check(int(bus[1]) == result['soc_count'], f'Wrong SoC count for {cpu} {name}')
                counts.append((result['instructions'],result['segments'],bus[0]))
                if cpu == 'openla500':
                    check(ipc == result['ipc'] <= 1, f'Wrong reference IPC for {name}')
                    if reference_counts is not None:
                        reference_counts[name] = (result['instructions'], result['cycles'])
            check(counts[0] == counts[1], f'Paired retirement mismatch for {name}')
    return dict(name='OpenLA500', commit=meta['commit'], ipc=statistics.geometric_mean(ref.values()),
                sha256=sha(path), chiplab=meta['chiplab'])


def package(out, release):
    if (out / 'perf20').resolve() != sim.perf_images.REPORT:
        (out / 'perf20').mkdir(exist_ok=True)
        for path in (sim.perf_images.MANIFEST, sim.perf_images.ARCHIVE):
            shutil.copyfile(path, out / 'perf20' / path.name)
    files = [*sim.rtl_sources(), sim.ROOT / "ref.csv", *sorted(sim.TB.glob("*.*")),
             *sorted((sim.ROOT / "script").glob("*.*")), release / "soc_top.bit"]
    for base in [sim.TB / "compare", sim.ROOT / "script/compare"]:
        files.extend(p for p in sorted(base.rglob("*")) if p.suffix in (".c",".h",".svh",".py",".sh"))
    inputs = [*files, sim.perf_images.MANIFEST, sim.perf_images.ARCHIVE]
    (out / "manifest.sha256").write_text("".join(
        f"{sha(path)}  {path.relative_to(sim.ROOT)}\n" for path in inputs if path.is_file()))
    with tarfile.open(release / "la32r.tar.gz", "w:gz") as archive:
        for path in [*files, sim.ROOT / "README.md", sim.ROOT / ".gitignore"]:
            if path.is_file():
                archive.add(path, arcname=path.relative_to(sim.ROOT))
        archive.add(out, arcname="reports")


def same_rtl(impl):
    files = sorted((impl / "IP/myCPU").glob("*.sv"))
    check({p.name: sha(p) for p in files} == rtl_hashes(), f"RTL mismatch in {impl}")
    chip = subprocess.check_output(["git", "-C", sim.CHIP, "rev-parse", "HEAD"], text=True)
    check(chip == read(impl / "chiplab.commit"), "ChipLab revision mismatch")


def check_xsim(text, name):
    check(text.count("----PASS!!!") == 1 and not re.search(
        r"Assertion violation|error:|fatal:|ERRO[RE]!!!|Fail!!!Total", text, re.I),
        f"XSim reported an error or an assertion failure in {name}")


def timing_trials(files):
    """Record both passing and failing routed designs of the same CPU."""
    trials = []
    for path in files:
        work = path.parent
        same_rtl(work)
        subprocess.run(["sha256sum", "--quiet", "--check", "inputs.sha256"],
                       cwd=work, check=True)
        with path.open(newline="") as f:
            row, = csv.DictReader(f)
        run = work / "fpga/nscscc-team/run_vivado"
        report = run / "timing_summary.rpt"
        text = read(report)
        section = re.search(r"^\s*WNS\(ns\).*\n.*\n\s*(.*)", text, re.M)
        fields = section[1].split() if section else []
        check(len(fields) >= 8 and fields[0] == row["wns_ns"] and fields[4] == row["whs_ns"],
              f"Inconsistent timing summary for {path}")
        row.update(tns_ns=fields[1], setup_failures=int(fields[2]),
                   ths_ns=fields[5], hold_failures=int(fields[6]))
        row["pll_mhz"] = sim.pll_clock(sim.pll_parameters(work), row)
        check(float(row["sys_period_ns"]) == 10 and
              read(run / "create_project.tcl") ==
              read(sim.CHIP / "fpga/nscscc-team/run_vivado/create_project.tcl"),
              f"Unexpected setup for {path}")
        row["passed"] = (float(row["wns_ns"]) > 0 and float(row["whs_ns"]) >= 0 and
                         "All user specified timing constraints are met." in text)
        row["report_sha256"] = sha(report)
        trials.append(row)
    return sorted(trials, key=lambda t: float(t["cpu_mhz"]))


def crosscheck(directories, benches, perf, raw=None):
    results = {}
    for directory in directories:
        same_rtl(directory)
        subprocess.run(["sha256sum", "--quiet", "--check", "inputs.sha256"],
                       cwd=directory, check=True)
        for name in benches:
            log = directory / (name + ".log")
            if not log.exists():
                continue
            check(name not in results, f"Duplicate XSim result for {name}")
            text = read(log)
            check_xsim(text, name)
            binary = directory / "software/examples/nscscc_perf/obj" / name / "inst_data.bin"
            check(sha(binary) == sha(sim.image_path(name)), f"XSim image mismatch for {name}")
            xs = sim.program_counts(name, text)
            vl = sim.parse_log(name, perf / f"{name}.log")
            results[name] = [name, vl["soc_count"], xs["soc_count"],
                             vl["cpu_count"], xs["cpu_count"], sha(log)]
            if raw is not None:
                raw[name] = log
    check(set(results) == set(benches), f"Missing XSim results for {set(benches)-set(results)}")
    return [results[name] for name in benches]


def check_logs(mode, names):
    out = sim.BUILD / ("sim-" + mode)
    binary = sim.binary_id(out)
    lines = []
    for name in names:
        log = out / f"{name}.log"
        row = sim.parse_log(name, log)
        row.update(binary=binary, image=sim.digest([sim.image_path(name)]))
        check(row == json.loads(read(out / f"{name}.json")), f"Stale {name} log")
        lines.append(f"=== {name} ===\n" + read(log).replace("\x01", ""))
    return binary, "\n".join(lines)


EVENTS = {
    "dual_load": "同一行双读", "line_dual": "页内跨行双读", "page_dual": "跨页双读",
    "annul_ale": "取消错误路径的未对齐整字加载", "late_cmp": "延迟分支比较",
    "late_store": "加载到存储转发", "recovered": "命中分支恢复缓冲",
    "paired_off": "非零偏移的指针与访存配对", "mulh": "有符号或无符号高位乘法",
    "triples": "第三发射槽退休指令",
}


def pipeline_results(text, legacy=False):
    parts = re.split(r"^seed (\d+)$", text, flags=re.M)
    seeds = list(map(int, parts[1::2]))
    check(seeds and len(seeds) == len(set(seeds)), "Missing or duplicate pipeline seeds")
    check(not re.search(r"^coverage |^pipeline PASS |%Error|%Fatal|FAIL", parts[0], re.M),
          "Unpaired pipeline output")
    keys = [key for key in EVENTS if key != "triples" or not legacy]
    coverage = dict.fromkeys(keys, 0)
    retired = 0
    for seed, block in zip(seeds, parts[2::2]):
        events = re.findall(r"^coverage (.+)$", block, re.M)
        results = re.findall(r"^pipeline PASS cycles=\d+ retired=(\d+) (.+)$", block, re.M)
        check(len(events) == len(results) == 1 and not re.search(r"%Error|%Fatal|FAIL", block),
              f"Incomplete pipeline test for seed {seed}")
        count, details = results[0]
        event = dict(re.findall(r"(\w+)=(\d+)", events[0]))
        if not legacy:
            triple = re.search(r"\btriples=(\d+)\b", details)
            check(triple is not None, f"Missing triple-issue count for seed {seed}")
            event["triples"] = triple[1]
        check(int(count) > 0 and all(int(event.get(k, 0)) > 0 for k in keys),
              f"Incomplete dependency, replay or issue coverage for seed {seed}")
        retired += int(count)
        for key in keys:
            coverage[key] += int(event[key])
    return dict(pipeline_seeds=seeds, pipeline_retired=retired, coverage=coverage)


def loop_results(text):
    expected = {(shape, store, timing) for shape in range(3) for store in (0, 1)
                for timing in range(5 if store else 6)}
    fields = ("retired", "groups", "exits", "replays", "reject", "collision", "traps")
    totals = dict.fromkeys(fields, 0)
    done = "Loop buffer tests passed (33)."
    check(text.rstrip().endswith(done) and text.count(done) == 1 and
          not re.search(r"%Error|%Fatal|FAIL", text), "Loop buffer suite did not finish cleanly")
    cases = re.split(r"^loop shape=(\d+) store=(\d+) timing=(\d+)$", text, flags=re.M)
    check(len(cases) == 1 + 4 * len(expected) and len(re.findall(r"^PASS ", text, re.M)) == len(expected),
          "Expected all 33 loop buffer tests")
    for offset in range(1, len(cases), 4):
        key = tuple(map(int, cases[offset:offset + 3]))
        check(key in expected, f"Duplicate or unexpected loop buffer case {key}")
        expected.remove(key)
        _, store, timing = key
        results = re.findall(r"^PASS (.+)$", cases[offset + 3], re.M)
        check(len(results) == 1, f"Missing or duplicate result for loop buffer case {key}")
        counts = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", results[0])}
        check(all(k in counts for k in fields) and counts["retired"] > 0 and counts["groups"] > 0
              and counts["traps"] == int(1 <= timing <= 4), f"Bad loop buffer counters for {key}")
        if not store and timing in (2, 5):
            check(counts["collision"] == 1, f"Missing exit and rejection collision for {key}")
        if timing in (1, 4) or (timing == 2 and store):
            check(counts["replays"] > 0, f"Missing replay for {key}")
        else:
            check(counts["exits"] == 1, f"Missing exit for {key}")
        for name in fields:
            totals[name] += counts[name]
    return dict(loop_buffer=33, loop_coverage=totals)


def write_summary(out, summary, rows):
    c = summary["clock"]
    passed = "达标" if summary["target_met"] else "未达标"
    original = "达标" if summary["original_target_met"] else "未达标"
    lines = [
        "# LA32R 测试与实现结果", "",
        f"按独立镜像仿真 IPC 和实现主频折算，综合加速比为 **{summary['speedup']:.9f} 倍**。"
        f"最新目标要求严格高于 10 倍，本次**{passed}**。原目标至少 8 倍，本次{original}。",
        f"20 项 IPC 的几何平均值为 {summary['ipc']:.6f}，"
        f"相对参考核的 IPC 比值几何平均数为 {summary['ipc_ratio']:.9f}。"
        f"参考主频为 {summary['reference_mhz']:.3f} MHz。按本轮 IPC 计算，"
        f"超过 10 倍的主频须高于 {summary['required_mhz']:.9f} MHz，"
        f"达到 8 倍的主频须至少为 {summary['original_required_mhz']:.9f} MHz。"
        "判定使用未舍入的数值。",
        "",
        "| 指标 | 实测结果 |", "|---|---:|",
        "| NSCSCC 功能测试 | Verilator 58/58，XSim 58/58 |",
        "| 扩展指令测试 | 81/81 |",
        "| 独立镜像性能测试 | 20/20 |",
        ("| 合并镜像拨码测试 | 20/20 |" if summary.get('allbench') == 20 else
         "| 合并镜像拨码测试 | [历史单轮 20/20](stock/allbench.txt) |"),
        "| Linux | 已执行用户态 shell 命令 |",
        f"| CPU 时钟 | {summary['pll_mhz']:.9f} MHz |",
        f"| 系统时钟 | {1000 / float(c['sys_period_ns']):.3f} MHz |",
        f"| 全 SoC WNS | {float(c['wns_ns']):+.3f} ns |",
        f"| 全 SoC WHS | {float(c['whs_ns']):+.3f} ns |",
        "", "## 独立镜像的计时区间", "",
        "默认在一次启动内迭代 20 轮。`fireye_A0` 和 `fireye_C0` 按原程序限制分别执行 1 和 4 轮。"
        "两核使用同一组[独立镜像](perf20/images.json)和默认延迟 SRAM。"
        "每项先汇总所有计时段内的退休指令和 CPU 周期，再计算 IPC。", "",
        "| 程序 | 轮数 | 计时段 | 退休指令 | 自研核周期 | OpenLA500 周期 | 自研核 IPC | OpenLA500 IPC | IPC 比 |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    if 'reference' in summary:
        r = summary['reference']
        lines[4:4] = ["", f"参考核为 OpenLA500 `{r['commit'][:7]}`，20 项 IPC 几何平均为 {r['ipc']:.9f}。"
                      "见[两核原始计时日志](openla500.zip)。"]
    for r in rows:
        name = r['bench']
        lines.append(f"| {name} | {sim.perf_images.rounds(name)} | {sim.perf_images.segments(name)} | "
                     f"{r['instructions']} | {r['cycles']} | {r.get('open_cycles', '—')} | "
                     f"{float(r['ipc']):.6f} | {float(r['ref_ipc']):.6f} | {float(r['ratio']):.4f} |")
    board = out / 'board/speedup.csv'
    if board.exists():
        with board.open() as stream:
            last = list(csv.reader(stream))[-1]
        check(last[0] == 'geomean', 'Missing board score')
        lines[2:2] = [f"FPGA 实板 20 项几何平均加速比为 **{float(last[-1]):.9f} 倍**。"
                      "见[逐项实板对比与差异分析](../README.md#实板逐项对比)及[板上计数汇总](board/speedup.csv)。", ""]
    lines += ["", "CPU 周期与指令均在 `get_count()` 对应的 SoC 计时器读取指令退休时取样。"
              "合并镜像只检查功能，未计入几何平均。",
              "", "完整精度见 [ipc.csv](ipc.csv) 和 [score.json](score.json)。",
              "时序见 [timing_summary.rpt](timing_summary.rpt)，串口输出见 [uart.txt](uart.txt)。"]
    p = summary["pll"]
    lines += ["", "## 时钟与分频", "",
              f"PLL 输入频率为 {1000 / p['CLKIN1_PERIOD']:g} MHz，"
              f"输入分频为 {p['DIVCLK_DIVIDE']}，反馈倍频为 {p['CLKFBOUT_MULT']}，"
              f"CPU 和系统时钟的输出分频分别为 {p['CLKOUT0_DIVIDE']} 和 {p['CLKOUT1_DIVIDE']}。"
              "计分采用 PLL 分频比。"
              f"Vivado 在[时钟报告](clocks.rpt)中将 CPU 周期显示为 {c['cpu_period_ns']} ns，"
              f"直接取该值的倒数会得到 {float(c['cpu_mhz']):.6f} MHz。"]
    if "xsim_perf" in summary:
        lines += ["", "## XSim 性能交叉验证", "",
                  f"官方测试台通过 {summary['xsim_perf']} 项。"
                  f"两种仿真器打印的 SoC 和 CPU 计数有 {summary['xsim_counts_equal']} 项完全相同。"
                  "见[逐项计数和日志哈希](xsim-perf.csv)及[原始日志](xsim-perf.tar.gz)。"
                  "IPC 使用 Verilator 的退休指令和 CPU 周期计数。"]
    if "timing_trials" in summary:
        lines += ["", "## 同版 RTL 的布线结果", "",
                  "各轮使用同一个建工程脚本和 100 MHz 系统时钟。"
                  "时序未通过的结果不参与计分。见[频率扫描记录](sweep.csv)。", "",
                  "| CPU 频率 (MHz) | WNS (ns) | WHS (ns) | 建立时间违规端点 | 保持时间违规端点 | 时序 |",
                  "|---:|---:|---:|---:|---:|---|"]
        for r in summary["timing_trials"]:
            status = "通过" if r["passed"] else "未通过"
            lines.append(f"| {r['pll_mhz']:.6f} | {float(r['wns_ns']):+.3f} | "
                         f"{float(r['whs_ns']):+.3f} | {r['setup_failures']} | {r['hold_failures']} | {status} |")
    if "coverage" in summary:
        fields = summary["coverage"]
        lines += ["", "## 随机背压与定向相关测试", "",
                  f"共 {len(summary['pipeline_seeds'])} 组随机种子，"
                  f"顺序模型核对 {summary['pipeline_retired']:,} 条退休指令。"
                  "每组均要求触发下列所有事件。见[流水线日志](pipeline.txt)。",
                  "", "| 事件 | 总次数 |", "|---|---:|"]
        for key, label in EVENTS.items():
            lines.append(f"| {label} | {fields[key]:,} |")
    if "loop_buffer" in summary:
        loop = summary["loop_coverage"]
        lines += ["", "## 循环缓冲定向测试", "",
                  f"通过 {summary['loop_buffer']}/33 项，覆盖三种分支位置、读写循环、中断和异常返回。"
                  f"共核对 {loop['retired']:,} 条退休指令，触发 {loop['traps']} 次中断、"
                  f"{loop['replays']} 次重放和 {loop['collision']} 次循环退出与访问拒绝同时发生的情况。"
                  "见[循环缓冲日志](loop-buffer.txt)。"]
    lines += ["", "## 离线复核", "",
              "在仓库根目录运行 `python3 script/verify_release.py`，"
              "可用 [Verilator 日志](perf.txt)、参考 IPC 和布线报告复算得分。"
              "默认要求综合加速比严格高于 10 倍。加上 `--original-target` 可按原目标至少 8 倍复核。"
              "在解压后的交付包里加上 `--require-bit` 可强制检查 bit 流。"
              "详见[布线状态](route_status.rpt)、[设计规则检查](soc_top_drc_routed.rpt)"
              "和[关键路径](critical_paths.rpt)。"]
    (out / "README.md").write_text("\n".join(lines) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--impl", type=Path, required=True, help="Directory containing timing.csv")
    parser.add_argument("--timing-trial", type=Path, action="append", default=[],
                        help="Additional timing.csv to report, including failed frequencies")
    parser.add_argument("--xsim", type=Path, required=True, help="Directory containing func.log")
    parser.add_argument("--xsim-perf", type=Path, action="append", default=[],
                        help="Official XSim performance run directory. Repeat for separate groups.")
    parser.add_argument("--linux", type=Path, required=True, help="Directory containing uart.log")
    parser.add_argument("--unit", type=Path, help="Output of script/unit.sh")
    parser.add_argument("--pipeline", type=Path, help="Output of script/pipeline.sh")
    parser.add_argument("--loop-buffer", type=Path, help="Output of script/loop_buffer.sh (33 cases)")
    parser.add_argument("--profile", type=Path, help="Validated issue counter CSV from profile_perf.py")
    parser.add_argument("--output", type=Path, default=sim.ROOT / "reports")
    sim.add_target_option(parser)
    args = parser.parse_args()
    perf = sim.BUILD / "sim-perf"
    cases = sim.BUILD / "sim-allbench"
    ext = sim.BUILD / "extfunc"
    same_rtl(args.impl)
    same_rtl(args.xsim)
    timing = args.impl / "timing.csv"
    mhz = sim.implementation_clock(timing)
    with timing.open(newline="") as f:
        clock, = csv.DictReader(f)
    project = args.impl / "fpga/nscscc-team/run_vivado"
    bit = project / "project/loongson.runs/impl_1/soc_top.bit"
    check(bit.stat().st_size > 0, "Missing bitstream")
    check(re.search(r"nets with routing errors[. ]+:\s+0\s+:", read(project / "route_status.rpt")),
          "Routing errors")
    timing_rpt = read(project / "timing_summary.rpt")
    check("All user specified timing constraints are met." in timing_rpt, "Timing summary failed")
    check(read(project / "create_project.tcl") == read(sim.CHIP / "fpga/nscscc-team/run_vivado/create_project.tcl"),
          "Project script changed")
    for p in (sim.CHIP / "fpga/nscscc-team/constraints").glob("*.xdc"):
        check(sha(p) == sha(args.impl / p.relative_to(sim.CHIP)), f"Constraint changed: {p}")
    benches = sim.reference()
    _, func = check_logs("func", ["func"])
    model, results = check_logs("perf", benches)
    xlog = read(args.xsim / "func.log")
    check_xsim(xlog, "func")
    points = re.findall(r"Number 8'd(\d+) Functional Test Point PASS", xlog)
    check(list(map(int, points)) == list(range(1, 59)) and "----PASS!!!" in xlog, "XSim failed")
    config = json.loads(read(cases / "cases.json"))
    switches = {b: sim.allbench_switch(b) for b in benches}
    check(config["binary"] == model and config["switches"] == switches and
          config["image"] == sim.digest([sim.image_path("allbench")]), "Stale allbench")
    combined = []
    for name in benches:
        log = cases / f"{name}.log"
        sim.parse_log(name, log)
        combined.append(f"=== {name} ===\n" + read(log).replace("\x01", ""))
    linux = args.linux
    inputs = {Path(name).name: value for value, name in
              (line.split(maxsplit=1) for line in read(linux / "inputs.sha256").splitlines())}
    for path in [*sim.rtl_sources(), sim.TB / "linux.cpp", sim.TB / "linux_tb.sv",
                 sim.CHIP / "software/examples/linux/vmlinux", linux / "image/obj/rom.vlog"]:
        check(inputs[path.name] == sha(path), f"Linux input changed: {path}")
    check("LA32R_LINUX_OK" in read(linux / "uart.log").splitlines()
          and "LINUX PASS" in read(linux / "status.log").splitlines(), "Linux failed")
    extra_log = read(ext / "status.log")
    check("EXTFUNC PASS 81/81" in extra_log and
          list(map(int, re.findall(r"^Test (\d+) PASS", extra_log, re.M))) == list(range(1, 82)),
          "Supplementary tests failed")
    subprocess.run(["sha256sum", "--quiet", "--check", ext / "inputs.sha256"],
                   cwd=sim.ROOT, check=True)

    sim.score(argparse.Namespace(mhz=None, timing=None, original_target=args.original_target), perf)
    with (perf / "ipc.csv").open(newline="") as f:
        rows = list(csv.DictReader(f))
    ratio = statistics.geometric_mean(float(r["ratio"]) for r in rows)
    ipc = statistics.geometric_mean(float(r["ipc"]) for r in rows)
    summary = dict(clock=clock, workload='round20', **sim.metrics(ipc, ratio, mhz),
                   pll=sim.pll_parameters(args.impl), pll_mhz=mhz,
                   func=58, xsim_func=58, extfunc=81, perf=len(rows), allbench=len(combined),
                   bitstream_sha256=sha(bit), rtl_sha256=rtl_hashes(),
                   chip=read(args.impl / "chiplab.commit").strip())
    out = args.output
    out.mkdir(parents=True, exist_ok=True)
    reference_logs = sim.ROOT/'reports/openla500.zip'
    if reference_logs.exists():
        reference_counts = {}
        summary['reference'] = openla500_reference(reference_logs.parent, reference_counts)
        for r in rows:
            name = r["bench"]
            instructions, cycles = reference_counts[name]
            check(int(r['instructions']) == instructions, f"Different workload for {name}")
            r.update(rounds=sim.perf_images.rounds(name), segments=sim.perf_images.segments(name),
                     open_cycles=cycles)
        if out.resolve() != reference_logs.parent:
            shutil.copyfile(reference_logs, out/reference_logs.name)
    if args.timing_trial:
        paths = {p.resolve() for p in [timing, *args.timing_trial]}
        trials = timing_trials(paths)
        summary["timing_trials"] = trials
        with (out / "sweep.csv").open("w", newline="") as f:
            writer = csv.DictWriter(f, fieldnames=trials[0], lineterminator="\n")
            writer.writeheader()
            writer.writerows(trials)
    else:
        (out / "sweep.csv").unlink(missing_ok=True)
    if args.xsim_perf:
        raw = {}
        checked = crosscheck(args.xsim_perf, benches, perf, raw)
        with tarfile.open(out / "xsim-perf.tar.gz", "w:gz") as logs:
            for name in benches:
                logs.add(raw[name], arcname=f"{name}.log")
        summary.update(xsim_perf=len(checked), xsim_counts_equal=sum(
            soc_v == soc_x and cpu_v == cpu_x for _, soc_v, soc_x, cpu_v, cpu_x, _ in checked))
        with (out / "xsim-perf.csv").open("w", newline="") as f:
            writer = csv.writer(f, lineterminator="\n")
            writer.writerow(["bench", "verilator_soc", "xsim_soc", "verilator_cpu",
                             "xsim_cpu", "xsim_log_sha256"])
            writer.writerows(checked)
    else:
        (out / "xsim-perf.csv").unlink(missing_ok=True)
        (out / "xsim-perf.tar.gz").unlink(missing_ok=True)
    if args.unit:
        check("Unit tests passed (12)." in read(args.unit), "Incomplete unit tests")
        shutil.copyfile(args.unit, out / "unit.txt")
    if args.pipeline:
        summary.update(pipeline_results(read(args.pipeline)))
        shutil.copyfile(args.pipeline, out / "pipeline.txt")
    if args.loop_buffer:
        summary.update(loop_results(read(args.loop_buffer)))
        shutil.copyfile(args.loop_buffer, out / "loop-buffer.txt")
    if args.profile:
        with args.profile.open(newline="") as f:
            samples = list(csv.DictReader(f))
        def windows(items):
            return sorted((r["bench"], r["cycles"], r["instructions"]) for r in items)
        check(windows(rows) == windows(samples), "Profile disagrees with timing windows")
        shutil.copyfile(args.profile, out / "profile.csv")
    for path, arg in [("unit.txt", args.unit), ("pipeline.txt", args.pipeline),
                      ("loop-buffer.txt", args.loop_buffer), ("profile.csv", args.profile)]:
        if not arg:
            (out / path).unlink(missing_ok=True)
    with (out / "ipc.csv").open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=rows[0], lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    for p in [timing, linux / "inputs.sha256", cases / "cases.json",
              bit.parent / "soc_top_drc_routed.rpt", bit.parent / "soc_top_bus_skew_routed.rpt",
              *(project / f"{name}.rpt" for name in
                ("timing_summary", "utilization", "clocks", "route_status", "critical_paths"))]:
        shutil.copyfile(p, out / p.name)
    for p in [linux / "uart.log", linux / "status.log", args.xsim / "func.log"]:
        shutil.copyfile(p, out / (p.stem + ".txt"))
    (out / "func-verilator.txt").write_text(func)
    (out / "perf.txt").write_text(results)
    (out / "allbench.txt").write_text("\n".join(combined))
    (out / "extfunc.txt").write_text(extra_log)
    (out / "score.json").write_text(json.dumps(summary, indent=2) + "\n")
    write_summary(out, summary, rows)
    release = sim.BUILD / "release"
    release.mkdir(exist_ok=True)
    shutil.copyfile(bit, release / "soc_top.bit")
    (release / "project.txt").write_text(str((project / "project/loongson.xpr").resolve()) + "\n")
    package(out, release)
    print(f"Verified logs, reports and bitstream for {mhz:.6f} MHz. Evidence saved in {out}")
    sim.report_targets(summary, args.original_target)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        sys.exit(str(exc))
