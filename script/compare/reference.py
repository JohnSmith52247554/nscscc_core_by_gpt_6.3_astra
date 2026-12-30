"""Refresh the 20-point reference from validated default-SRAM measurements."""
import csv
import io
import json
import re
import zipfile

from model import CPUS, OUT, PIN, ROOT, check_open, model_dir, sim
from report import GM, digest, load_pair, model, require, write_table
from run import dest
import evidence
import verify_release

REPORTS = ROOT/'reports'


def archive(names, pairs):
    d = model_dir('openla500','default')
    meta = json.loads((d/'build.json').read_text())
    meta.update(commit=PIN, images={r['bench']:r['image_sha256'] for r in pairs})
    require((d/'soc_config.vh').read_bytes() == (sim.SOC/'soc_config.vh').read_bytes(),
            'Expected unmodified competition SRAM configuration')
    require((d/'stage/ram_wrap/axi_wrap_ram.v').read_bytes() ==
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
                log = dest(('official',name,'stock','default'),cpu).with_suffix('.log')
                add(f'{cpu}/{name}.log',log.read_bytes().replace(str(ROOT).encode(),b'.'))
    temp.replace(path)


def update_readme(score):
    path = ROOT / 'README.md'
    text = path.read_text()
    text = re.sub(r'^(?:本版|采用 OpenLA500 实测参考 IPC，)综合加速比为 .*?\[验收报告\]',
                  f"采用 OpenLA500 实测参考 IPC，综合加速比为 **{score['speedup']:.6f} 倍**。"
                  f"20 项 IPC 的几何平均值为 **{score['ipc']:.6f}**，相对参考核为 **{score['ipc_ratio']:.6f} 倍**。[验收报告]",
                  text, count=1, flags=re.M)
    text = re.sub(r'10 倍对应的临界频率为 [0-9.]+ MHz',
                  f"10 倍对应的临界频率为 {score['required_mhz']:.6f} MHz",text)
    path.write_text(text)


def main():
    check_open()
    model('openla500','func')
    sim.parse_log('func',OUT/'func.log')
    summary = json.loads((REPORTS/'score.json').read_text())
    require(evidence.rtl_hashes()==summary['rtl_sha256'], 'Release RTL changed')
    require(digest(sim.BUILD/'release/soc_top.bit')==summary['bitstream_sha256'], 'Bitstream changed')
    mhz = verify_release.verify_timing(summary)
    names = list(sim.reference())
    pairs = [load_pair(('official',name,'stock','default'))[0] for name in names]
    require(len(pairs)==20 and sim.REFERENCE_MHZ==33.333, 'Unexpected scoring rules')
    archive(names,pairs)
    rows = [dict(bench=r['bench'],instructions=r['instructions'],cycles=r['ours_cycles'],
                 ipc=r['ours_ipc'],ref_ipc=r['open_ipc'],ratio=r['ours_ipc']/r['open_ipc']) for r in pairs]
    buf = io.StringIO()
    writer = csv.writer(buf,lineterminator='\n')
    writer.writerow(['bench','ipc'])
    writer.writerows((r['bench'],r['ref_ipc']) for r in rows)
    temp = OUT/'ref.csv'
    temp.write_text(buf.getvalue())
    temp.replace(ROOT/'ref.csv')
    summary['reference'] = evidence.openla500_reference(REPORTS)
    summary.update(sim.metrics(GM(r['ipc'] for r in rows),GM(r['ratio'] for r in rows),mhz))
    write_table(REPORTS/'ipc.csv',rows)
    (REPORTS/'score.json').write_text(json.dumps(summary,indent=2)+'\n')
    evidence.write_summary(REPORTS,summary,rows)
    update_readme(summary)
    evidence.package(REPORTS,sim.BUILD/'release')
    verify_release.main()


if __name__ == '__main__':
    main()
