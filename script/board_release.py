#!/usr/bin/env python3
"""Build the pinned reference core and package two routed ChipLab performance runs."""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
import zipfile

from compare import model
import sim

RUN = Path('fpga/nscscc-team/run_vivado')
SOC = sim.SOC.relative_to(sim.CHIP)
IMAGE = sim.image_path('allbench', stock=True).relative_to(sim.CHIP)
PART = 'xc7a200tfbg676-2'
SCRIPTS = sim.ROOT / 'script'
RELEASE = sim.BUILD / 'release'


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def sources(cpu):
    if cpu == 'ours':
        return list(sim.SRC.iterdir())
    return [*model.LA.glob('*.v'), *model.LA.glob('*.h')]


def build_reference():
    # Stage the same launcher without changing the original release inputs.
    # ChipLab already supplies the two cache SRAM modules in ram_wrap/.
    base = Path(tempfile.mkdtemp(prefix='board-openla500-', dir=sim.BUILD))
    (base / 'chiplab').symlink_to(sim.CHIP, target_is_directory=True)
    for directory in ['src', 'script']:
        (base / directory).mkdir()
    for src in sources('openla500'):
        shutil.copy2(src, base / 'src')
    for name in ['vivado.sh', 'vivado.tcl']:
        shutil.copy2(SCRIPTS / name, base / 'script')
    subprocess.run(['bash', base / 'script/vivado.sh', 'impl', '33.333'], check=True)


def inspect(work, cpu):
    run = work / RUN
    impl = run / 'project/loongson.runs/impl_1'
    proj = ET.parse(run / 'project/loongson.xpr')
    for name, strategy in [('synth_1', 'Flow_PerfOptimized_high'), ('impl_1', 'Performance_Explore')]:
        node = proj.find(f".//Run[@Id='{name}']")
        check(node.get('Part') == PART and node.find('Strategy/StratHandle').get('Name') == strategy,
              f'{cpu} wrong part or strategy in {name}')
    check((work / 'chiplab.commit').read_text().strip() == model.git(sim.CHIP, 'rev-parse', 'HEAD'),
          'ChipLab version mismatch')
    for rel in [RUN / 'create_project.tcl', RUN.parent / 'constraints/soc_lite.xdc',
                SOC / 'soc_config.vh', SOC / 'soc_top.v', SOC / 'ram_wrap/axi_wrap_ddr.v', IMAGE]:
        check(sha(work / rel) == sha(sim.CHIP / rel), f'{cpu} unexpected {rel}')
    rtl = {p.name: sha(p) for p in sources(cpu)}
    check(rtl == {p.name: sha(p) for p in (work / 'IP/myCPU').iterdir()}, f'{cpu} RTL mismatch')
    subprocess.run(['sha256sum', '--quiet', '-c', 'inputs.sha256'], cwd=work, check=True)

    with (work / 'timing.csv').open() as f:
        row, = csv.DictReader(f)
    mhz = sim.pll_clock(sim.pll_parameters(work), row)
    check(math.isclose(mhz, 137.5 if cpu == 'ours' else 100 / 3), f'{cpu} wrong clock')
    report = (run / 'timing_summary.rpt').read_text()
    summary = re.search(r'^\s*WNS\(ns\).*\n.*\n\s*(.*)', report, re.M)[1].split()
    check('All user specified timing constraints are met.' in report and
          summary[0] == row['wns_ns'] and float(summary[0]) > 0 and
          summary[4] == row['whs_ns'] and float(summary[4]) >= 0, f'{cpu} timing failed')
    clocks = (run / 'clocks.rpt').read_text()
    for clk in ['cpu', 'sys']:
        check(re.search(rf'^{clk}_clk\s+(\S+)', clocks, re.M)[1] == row[clk + '_period_ns'],
              f'{cpu} inconsistent {clk} clock')
    check(re.search(r'nets with routing errors[. ]+:\s+0\s+:', (run / 'route_status.rpt').read_text()),
          f'{cpu} routing errors')
    skew = (impl / 'soc_top_bus_skew_routed.rpt').read_text()
    check('Slack (MET)' in skew and 'VIOLATED' not in skew, f'{cpu} failed bus skew')
    drc = (impl / 'soc_top_drc_routed.rpt').read_text()
    check('Fully Routed' in drc and not re.search(r'\|\s*(Error|Critical Warning)\s*\|', drc),
          f'{cpu} DRC failed')

    bit = impl / 'soc_top.bit'
    header = bit.read_bytes()[:256]
    check(b'soc_top;' in header and b'7a200tfbg676' in header and bit.stat().st_size > 9000000,
          f'{cpu} bad bitstream')
    ltx = impl / 'soc_top.ltx'
    cores = json.loads(ltx.read_text())['ltx_root']['ltx_data'][0]['debug_cores']
    check({c['name'] for c in cores} >= {'u_jtag_axi_wrap/u_jtag_axi', 'vio'}, 'Missing debug cores')
    for probe in ['switch_vio', 'resetn_vio', 'led_rg0_OBUF', 'led_rg1_OBUF', 'num_data']:
        check(f'"{probe}"' in ltx.read_text(), f'{cpu} missing VIO probe {probe}')
    print(f"{cpu} {mhz:.6f} MHz, WNS {row['wns_ns']} ns, WHS {row['whs_ns']} ns, SHA256 {sha(bit)}")
    return dict(cpu=cpu, cpu_mhz=f'{mhz:.9f}', sys_mhz=100, wns_ns=row['wns_ns'],
                whs_ns=row['whs_ns'], bit_sha256=sha(bit), ltx_sha256=sha(ltx))


def package(ours, openla500):
    config = (sim.SOC / 'soc_config.vh').read_text()
    check(re.findall(r'^\s*`define\s+(RUN_\w+)', config, re.M) == ['RUN_PERF_TEST'],
          'Only the default competition performance configuration is allowed')
    image = sim.CHIP / IMAGE
    check(sha(image) == '282f5973ec19b0bd9f735b4f9dd62d319cd6df5d6e530985d14af346c43fa128',
          'Expected original ChipLab allbench binary')
    info = [inspect(ours, 'ours'), inspect(openla500, 'openla500')]
    check(info[0]['bit_sha256'] != info[1]['bit_sha256'], 'Duplicate bitstreams')
    RELEASE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=RELEASE) as stage:
        out = Path(stage) / 'nscscc-board'
        out.mkdir()
        for cpu, work in [('ours', ours), ('openla500', openla500)]:
            run = work / RUN
            impl = run / 'project/loongson.runs/impl_1'
            for ext in ['bit', 'ltx']:
                shutil.copyfile(impl / f'soc_top.{ext}', out / f'{cpu}.{ext}')
            reports = out / 'reports' / cpu
            reports.mkdir(parents=True)
            for src in [work / 'inputs.sha256', run / 'timing_summary.rpt', run / 'clocks.rpt',
                        run / 'route_status.rpt', run / 'utilization.rpt',
                        impl / 'soc_top_drc_routed.rpt', impl / 'soc_top_bus_skew_routed.rpt']:
                shutil.copyfile(src, reports / src.name)
        with (out / 'timing.csv').open('w', newline='') as f:
            writer = csv.DictWriter(f, fieldnames=list(info[0]))
            writer.writeheader()
            writer.writerows(info)
        for name in ['program_board.tcl', 'measure_board.tcl']:
            shutil.copyfile(SCRIPTS / name, out / name)
        shutil.copyfile(image, out / 'inst_data.bin')
        for repo, name in [(model.LA, 'OpenLA500'), (sim.CHIP, 'ChipLab')]:
            shutil.copyfile(repo / 'LICENSE', out / f'LICENSE-{name}.txt')
        notice = (sim.SOC / 'ram_wrap/axi_wrap_ddr.v').read_text().split('*/')[0] + '*/\n'
        (out / 'NOTICE.txt').write_text(notice + '\nChipLab ' + model.git(sim.CHIP, 'rev-parse', 'HEAD')
                                        + '\nOpenLA500 ' + model.PIN + '\n')
        guide = (sim.ROOT / 'BOARD.md').read_text()
        for row in info:
            # A new placement can change slack even with identical clocks.
            pattern = rf"^(\| .*? \| {row['cpu']}\.bit \| .*? \| 100 MHz \| ).*$"
            slack = f"{float(row['wns_ns']):+.3f} ns | {float(row['whs_ns']):+.3f} ns |"
            guide, edits = re.subn(pattern, lambda m: m[1] + slack, guide, flags=re.M)
            check(edits == 1, 'Missing timing row in the board guide')
        (out / 'README.txt').write_text(guide.replace('\n', '\r\n'), encoding='utf-8-sig')
        manifest = ''.join(f'{sha(p)}  {p.relative_to(out)}\n' for p in sorted(out.rglob('*')) if p.is_file())
        (out / 'SHA256SUMS.txt').write_text(manifest)
        archive = Path(stage) / 'nscscc-board.zip'
        with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
            for p in sorted(out.rglob('*')):
                if p.is_file():
                    z.write(p, p.relative_to(stage))
        with zipfile.ZipFile(archive) as z:
            check(z.testzip() is None, 'Bad ZIP CRC')
        # Keep any measurement directories next to an earlier unpacked release.
        shutil.copytree(out, RELEASE / out.name, dirs_exist_ok=True)
        archive.replace(RELEASE / archive.name)
        print(f'{RELEASE / archive.name}  {sha(RELEASE / archive.name)}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    cmd = parser.add_subparsers(dest='cmd', required=True)
    cmd.add_parser('build-openla500')
    pack = cmd.add_parser('pack')
    pack.add_argument('ours', type=Path, help='Vivado run directory containing timing.csv')
    pack.add_argument('openla500', type=Path, help='Vivado run directory containing timing.csv')
    args = parser.parse_args()
    model.check_open()
    if args.cmd == 'build-openla500':
        build_reference()
    else:
        package(args.ours, args.openla500)
