"""Offline consistency check for all comparison logs, independent of the build directory."""
import csv
import json
import zipfile

from model import CPUS, MEM, PIN, ROOT, sim
from report import REPORT, aggregate, compare, digest, images, require
from run import OFFICIAL_OPTS, combinations, parse
from report import pair_row, reference
from probe import PARAMS, permutation


def table(name):
    with (REPORT / name).open(newline='') as f:
        return list(csv.DictReader(f))


def check_fields(row, expected):
    for key, value in expected.items():
        require(row[key] == str(value), f"{key} differs for {row.get('bench',row.get('suite'))}")


def check_probe(pairs):
    rows = table('probe.csv')
    base = {r['mode']:r for r in pairs if r['bench']=='chase_256k' and r['opt']=='O2'}
    observed = set()
    with zipfile.ZipFile(REPORT/'probe.zip') as archive:
        root = zipfile.Path(archive)
        require(len(archive.infolist())==2*len(rows),'Missing pointer latency logs')
        for row in rows:
            j, sweep, mode = int(row['orbit']), int(row['read_sweep']), row['mode']
            a, b = PARAMS[j]
            final, (small,large) = permutation(a,b)
            observed.add((j,sweep,mode))
            check_fields(row,dict(multiplier=a,increment=b,final_index=final,lines16=small,lines64=large))
            name = f'walk{j}_read{sweep}'
            case = ('probe',name,'O2',mode) if (j,sweep)!=(0,0) else ('micro','chase_256k','O2',mode)
            logs = [dict(image=row['image_sha256'], **parse(case,cpu,root/case[1]/mode/(cpu+'.log')))
                    for cpu in CPUS]
            r = pair_row(case,*logs)
            check_fields(row,r)
            check_fields(row,{k:logs[1][k] for k in ('dbusy','d_miss','wb')})
            if (j,sweep)==(0,0):
                require(all(base[mode][k]==v for k,v in r.items()),'Pointer control differs')
    require(len(observed)==len(rows) and observed=={(j,s,m) for j in range(len(PARAMS))
            for s in (0,1) for m in ('default','fast')},'Wrong pointer sweep coverage')
    print(f'Verified {len(rows)} pointer permutations and cache-state pairs including controls.')


def main():
    meta = json.loads((REPORT/'experiment.json').read_text())
    require(meta['openla500'] == PIN, 'Wrong reference')
    # Archives predating the 20-round workload used stock image and table paths.
    official_opt = meta.get('official_opt', 'stock')
    require(official_opt in OFFICIAL_OPTS, 'Unknown official workload')
    stock = official_opt == 'stock'
    for line in (REPORT/'inputs.sha256').read_text().splitlines():
        sha, name = line.split(maxsplit=1)
        if stock and name in ('ref.csv', 'reports/ipc.csv'):
            name = 'reports/stock/' + name.split('/')[-1]
        if name.startswith(('src/', 'script/', 'tb/', 'reports/')) or name == 'ref.csv':
            require(digest(ROOT/name)==sha, f'Input changed: {name}')
    models = {(m['cpu'],m['mode']):m['binary'] for m in meta['models']}
    counters = table('counters.csv')
    pairs = table('pairs.csv')
    ref = sim.reference(stock=stock)
    cases = [case for s in meta['suites'] for case in combinations(s,None,images.OPTS,MEM,official_opt)]
    require(len(cases)==len(pairs)==meta['pairs'] and len(counters)==len(cases)*2, 'Incomplete tables')
    checked = []
    with zipfile.ZipFile(REPORT/'logs.zip') as z:
        root = zipfile.Path(z)
        require(len(z.infolist())==len(counters)+1, 'Log count mismatch')
        sim.parse_log('func',root/'func.log')
        for i, case in enumerate(cases):
            suite, name, opt, mode = case
            key = dict(suite=suite,bench=name,opt=opt,mode=mode)
            raw = []
            for j, cpu in enumerate(CPUS):
                record = counters[2*i+j]
                result = parse(case,cpu,root/'runs'/'/'.join(case)/(cpu+'.log'))
                check_fields(record,dict(**key,cpu=cpu,model=models[cpu,mode],**result))
                raw.append(dict(image=record['image'],**result))
            if suite == 'official' and mode == 'default':
                require(raw[0]['ipc']==ref[name], f'Scored IPC differs for {name}')
            checked.append(pair_row(case,*raw))
    compare(checked)
    for row, actual in zip(pairs,checked):
        check_fields(row,actual)
    groups = list(aggregate(checked))
    summary = table('groups.csv')
    require(len(groups)==len(summary),'Group count mismatch')
    for row, actual in zip(summary,groups):
        check_fields(row,actual)
    if 'official' in meta['suites']:
        old = table('reference.csv')
        require(len(old)==20,'Wrong historical benchmark count')
        for row,actual in zip(old,reference(checked)):
            check_fields(row,actual)
    if (REPORT/'probe.csv').exists() and 'micro' in meta['suites']:
        check_probe(checked)
    print(f"Verified {len(counters)} raw CPU logs, {len(pairs)} pairs and {len(groups)} groups.")


if __name__ == '__main__':
    main()
