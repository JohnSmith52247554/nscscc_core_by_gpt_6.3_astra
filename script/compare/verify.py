"""Offline consistency check for all comparison logs, independent of the build directory."""
import csv
import json
import zipfile

from model import CPUS, MEM, PIN, ROOT, sim
from report import REPORT, aggregate, compare, digest, images, require
from run import check_pair, combinations, parse


def table(name):
    with (REPORT / name).open(newline='') as f:
        return list(csv.DictReader(f))


def check_fields(row, expected):
    for key, value in expected.items():
        require(row[key] == str(value), f"{key} differs for {row.get('bench',row.get('suite'))}")


def main():
    meta = json.loads((REPORT/'experiment.json').read_text())
    require(meta['openla500'] == PIN, 'Wrong reference')
    for line in (REPORT/'inputs.sha256').read_text().splitlines():
        sha, name = line.split(maxsplit=1)
        if name.startswith(('src/', 'script/', 'tb/', 'reports/')) or name == 'ref.csv':
            require(digest(ROOT/name)==sha, f'Input changed: {name}')
    models = {(m['cpu'],m['mode']):m['binary'] for m in meta['models']}
    counters = table('counters.csv')
    pairs = table('pairs.csv')
    ref = sim.reference()
    cases = [case for s in meta['suites'] for case in combinations(s,None,images.OPTS,MEM)]
    require(len(cases)==len(pairs)==meta['pairs'] and len(counters)==len(cases)*2, 'Incomplete tables')
    checked = []
    with zipfile.ZipFile(REPORT/'logs.zip') as z:
        root = zipfile.Path(z)
        require(len(z.namelist())==len(counters)+1, 'Log count mismatch')
        sim.parse_log('func',root/'func.log')
        for i, (case,p) in enumerate(zip(cases,pairs)):
            suite, name, opt, mode = case
            key = dict(suite=suite,bench=name,opt=opt,mode=mode)
            raw = []
            for j, cpu in enumerate(CPUS):
                record = counters[2*i+j]
                result = parse(case,cpu,root/'runs'/'/'.join(case)/(cpu+'.log'))
                check_fields(record,dict(**key,cpu=cpu,model=models[cpu,mode],**result))
                raw.append(dict(image=record['image'],**result))
            reference, ours = raw
            ratio = check_pair(case,*raw)
            if suite == 'official' and mode == 'default':
                require(reference['ipc']==ref[name], f'Scored IPC differs for {name}')
            row = dict(**key,segments=ours['segments'],instructions=ours['instructions'],
                       ours_cycles=ours['cycles'],open_cycles=reference['cycles'],
                       ours_ipc=ours['ipc'],open_ipc=reference['ipc'],speedup=ratio,
                       path_hex=f"{ours['path']:016x}",image_sha256=ours['image'])
            for tag, r in [('ours',ours),('open',reference)]:
                row[tag+'_read_bytes'] = r['rd_bytes']
                row[tag+'_write_bytes'] = r['wr_bytes']
                for k in ('rd_req','wr_req','soc_ticks'):
                    row[tag+'_'+k] = r[k]
                for ch in ('r','b'):
                    n = r[ch+'_count']
                    row[tag+'_'+ch+'_latency'] = r[ch+'_wait']/n if n else ''
            checked.append(row)
    compare(checked)
    for row, actual in zip(pairs,checked):
        check_fields(row,actual)
    groups = list(aggregate(checked))
    summary = table('groups.csv')
    require(len(groups)==len(summary),'Group count mismatch')
    for row, actual in zip(summary,groups):
        check_fields(row,actual)
    print(f"Verified {len(counters)} raw CPU logs, {len(pairs)} pairs and {len(groups)} groups.")


if __name__ == '__main__':
    main()
