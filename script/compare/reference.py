"""Refresh the 20-point reference from validated default-SRAM measurements."""
import csv
import io
import json
import re
import zipfile

from model import CPUS, OUT, PIN, ROOT, check_open, model_dir, sim
from report import GM, digest, load_pair, model, require, write_table
from run import dest, records
import evidence
import verify_release

REPORTS = ROOT/'reports'


def case(name):
    return ('official', name, 'round20', 'default')


def archive(names, pairs):
    d = model_dir('openla500','default')
    meta = json.loads((d/'build.json').read_text())
    meta.update(commit=PIN, workload='round20', images={r['bench']:r['image_sha256'] for r in pairs})
    for cpu in CPUS:
        model_path = model_dir(cpu, 'default')
        require((model_path/'soc_config.vh').read_bytes() == (sim.SOC/'soc_config.vh').read_bytes(),
                'Expected unmodified competition SRAM configuration')
        require((model_path/'stage/ram_wrap/axi_wrap_ram.v').read_bytes() ==
                (sim.SOC/'ram_wrap/axi_wrap_ram.v').read_bytes(), 'Modified SRAM wrapper')
    path = REPORTS/'openla500.zip'
    temp = path.with_suffix('.tmp')
    with zipfile.ZipFile(temp,'w') as z:
        def add(name, data):
            z.writestr(zipfile.ZipInfo(name),data,compress_type=zipfile.ZIP_DEFLATED)
        add('config.json',json.dumps(meta,indent=2)+'\n')
        add('soc_config.vh',(d/'soc_config.vh').read_bytes())
        add('func.log',(OUT/'func.log').read_bytes().replace(str(ROOT).encode(),b'.'))
        for name in names:
            for cpu in CPUS:
                log = dest(case(name),cpu).with_suffix('.log')
                add(f'{cpu}/{name}.log',log.read_bytes().replace(str(ROOT).encode(),b'.'))
    temp.replace(path)


def update_readme(score):
    path = ROOT / 'README.md'
    text = path.read_text()
    line = (f"默认 20 轮仿真中，自研核 IPC 几何平均为 **{score['ipc']:.6f}**，"
            f"OpenLA500 为 **{score['reference']['ipc']:.6f}**。同频加速比为 **{score['ipc_ratio']:.6f} 倍**，"
            f"按自研核 {score['pll_mhz']:g} MHz、参考核 {score['reference_mhz']} MHz 折算为 **{score['speedup']:.6f} 倍**。")
    text, count = re.subn(r'(?<=<!-- sim-score -->\n).*?(?=\n<!-- /sim-score -->)', line, text, flags=re.S)
    require(count == 1, 'Missing simulation score section')
    text = re.sub(r'10 倍对应的临界频率为 [0-9.]+ MHz',
                  f"10 倍对应的临界频率为 {score['required_mhz']:.6f} MHz",text)
    path.write_text(text)


def measurements(pairs):
    rows, profile, logs = [], [], []
    for r in pairs:
        name = r['bench']
        log = dest(case(name), 'ours').with_suffix('.log').read_text(errors='replace')
        cleaned = log.replace('\x01', '').replace(str(ROOT), '.')
        logs.append(f'=== {name} ===\n' + re.sub(r'[ \t]+$', '', cleaned, flags=re.M))
        counts = dict(instructions=r['instructions'], cycles=r['ours_cycles'])
        profile.append(dict(bench=name, **counts, ipc=r['ours_ipc'], **records(log, 'ISSUE', 4)))
        rows.append(dict(bench=name, **counts, ipc=r['ours_ipc'], ref_ipc=r['open_ipc'],
                         ratio=r['ours_ipc']/r['open_ipc'], rounds=sim.perf_images.rounds(name),
                         segments=r['segments'], open_cycles=r['open_cycles']))
    return rows, profile, ''.join(logs)


def main():
    check_open()
    model('openla500','func')
    sim.parse_log('func',OUT/'func.log')
    summary = json.loads((REPORTS/'score.json').read_text())
    require(evidence.rtl_hashes()==summary['rtl_sha256'], 'Release RTL changed')
    require(digest(sim.BUILD/'release/soc_top.bit')==summary['bitstream_sha256'], 'Bitstream changed')
    mhz = verify_release.verify_timing(summary)
    names = sim.perf_images.BENCHES
    pairs = [load_pair(case(name))[0] for name in names]
    require(len(pairs)==20 and sim.REFERENCE_MHZ==33.333, 'Unexpected scoring rules')
    rows, profile, logs = measurements(pairs)
    archive(names,pairs)
    buf = io.StringIO()
    writer = csv.writer(buf,lineterminator='\n')
    writer.writerow(['bench','ipc'])
    writer.writerows((r['bench'],r['ref_ipc']) for r in rows)
    temp = OUT/'ref.csv'
    temp.write_text(buf.getvalue())
    temp.replace(ROOT/'ref.csv')
    if summary.get('workload') != 'round20':
        # The archived XSim and combined-image runs covered the shipped images.
        for field in ('xsim_perf', 'xsim_counts_equal', 'allbench'):
            summary.pop(field, None)
    summary['workload'] = 'round20'
    summary['reference'] = evidence.openla500_reference(REPORTS)
    summary.update(sim.metrics(GM(r['ipc'] for r in rows),GM(r['ratio'] for r in rows),mhz))
    write_table(REPORTS/'ipc.csv',rows)
    write_table(REPORTS/'profile.csv',profile)
    (REPORTS/'perf.txt').write_text(logs)
    (REPORTS/'score.json').write_text(json.dumps(summary,indent=2)+'\n')
    evidence.write_summary(REPORTS,summary,rows)
    update_readme(summary)
    evidence.package(REPORTS,sim.BUILD/'release')
    verify_release.main()


if __name__ == '__main__':
    main()
