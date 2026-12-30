"""Verify logs and paired execution before publishing any speed comparisons."""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import statistics
import subprocess
import zipfile

from model import CPUS, LA, MEM, OUT, PIN, ROOT, TB, check_open, git, model_dir, sim
from run import OFFICIAL_OPTS, SUITES, check_pair, combinations, dest, image_path, images, model, parse

REPORT = ROOT / 'reports/comparison'
GM = statistics.geometric_mean


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def require(ok, msg):
    if not ok:
        raise ValueError(msg)


def write_table(path, rows):
    with path.open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=list(rows[0]), lineterminator='\n')
        writer.writeheader()
        writer.writerows(rows)


def load_pair(case):
    suite, name, opt, mode = case
    image = digest(image_path(suite, name, opt))
    data = []
    for cpu in CPUS:
        item = dest(case, cpu)
        log = item.with_suffix('.log')
        row = json.loads(item.with_suffix('.json').read_text())
        expect = dict(suite=suite, bench=name, opt=opt, mode=mode, cpu=cpu,
                      model=model(cpu,mode), image=image, **parse(case,cpu,log))
        require(row == expect, f'Changed input, log or record for {item}')
        data.append(row)
    return pair_row(case,*data), data


def pair_row(case, ref, ours):
    suite, name, opt, mode = case
    ratio = check_pair(case, ref, ours)
    require(math.isclose(ours['ipc']/ref['ipc'],ratio), 'IPC mismatch')
    r = dict(suite=suite,bench=name,opt=opt,mode=mode,segments=ours['segments'],
             instructions=ours['instructions'],ours_cycles=ours['cycles'],open_cycles=ref['cycles'],
             ours_ipc=ours['ipc'],open_ipc=ref['ipc'],speedup=ratio)
    for tag, counters in [('ours',ours),('open',ref)]:
        r[tag+'_read_bytes'] = counters['rd_bytes']
        r[tag+'_write_bytes'] = counters['wr_bytes']
        for key in ['rd_req','wr_req','soc_ticks']:
            r[tag+'_'+key] = counters[key]
        for ch in ['r','b']:
            n = counters[ch+'_count']
            r[tag+'_'+ch+'_latency'] = counters[ch+'_wait']/n if n else ''
    r['path_hex'] = f"{ours['path']:016x}"
    r['image_sha256'] = ours['image']
    return r


def compare(rows):
    index = {(r['bench'], r['opt'], r['mode']):r for r in rows}
    require(len(index) == len(rows), 'Duplicate case')
    for r in rows:
        n, opt, mode = r['bench'], r['opt'], r['mode']
        base = index[n,opt,'default']
        other = r if r['suite'] == 'official' else index[n,'O2',mode]
        for k in ('image_sha256','segments','instructions','path_hex'):
            require(r[k]==base[k], f'{n} {opt} {k} differs across SRAM configurations')
        r['retention'] = r['speedup']/base['speedup']
        r['ours_cost'] = r['ours_cycles']/base['ours_cycles']
        r['open_cost'] = r['open_cycles']/base['open_cycles']
        r['opt_retention'] = r['speedup']/other['speedup']
        r['ours_opt_cost'] = r['ours_cycles']/other['ours_cycles']
        r['open_opt_cost'] = r['open_cycles']/other['open_cycles']
        r['slower'] = int(r['speedup'] < 1)
        r['loss_gt20'] = int(r['retention'] < .8)
        r['loss_gt40'] = int(r['retention'] < .6)


def aggregate(rows):
    groups = {}
    for r in rows:
        groups.setdefault((r['suite'],r['opt'],r['mode']),[]).append(r)
    for (suite,opt,mode), group in groups.items():
        worst = min(group,key=lambda r:r['speedup'])
        best = max(group,key=lambda r:r['speedup'])
        g = dict(suite=suite,opt=opt,mode=mode,n=len(group))
        for k in ('ours_ipc','open_ipc','speedup','retention','ours_cost','open_cost',
                  'opt_retention','ours_opt_cost','open_opt_cost'):
            g[k] = GM(r[k] for r in group)
        g.update(median=statistics.median(r['speedup'] for r in group),
                 worst=worst['bench'],minimum=worst['speedup'],best=best['bench'],maximum=best['speedup'])
        for k in ('slower','loss_gt20','loss_gt40'):
            g[k] = sum(r[k] for r in group)
        yield g


def reference(rows):
    selected = [r for r in rows if r['suite']=='official' and r['mode']=='default']
    if not selected:
        return
    opt = selected[0]['opt']
    require(opt in OFFICIAL_OPTS and all(r['opt']==opt for r in selected), 'Mixed official workloads')
    current = sim.reference(stock=opt=='stock')
    if opt == 'stock':
        # The original five-stage IPC table only covers the shipped images.
        with (REPORT/'original-ref.csv').open() as f:
            data = csv.reader(f)
            next(data)
            old = {name:float(value) for name,value in data}
    for r in selected:
        n = r['bench']
        result = dict(bench=n)
        if opt == 'stock':
            result['original_ref_ipc'] = old[n]
        result.update(ref_csv=current[n], open_ipc=r['open_ipc'], ours_ipc=r['ours_ipc'])
        if opt == 'stock':
            result.update(open_vs_original=r['open_ipc']/old[n], ours_vs_original=r['ours_ipc']/old[n])
        result['ours_vs_open'] = r['speedup']
        yield result


def provenance(cases, suites, official_opt='round20'):
    inputs = ([ROOT/'reports/stock/ref.csv', REPORT/'original-ref.csv', ROOT/'reports/stock/ipc.csv']
              if official_opt == 'stock' else [ROOT/'ref.csv'])
    if official_opt == 'round20' and 'official' in suites:
        inputs.extend([Path(sim.perf_images.__file__), sim.perf_images.MANIFEST, sim.perf_images.ARCHIVE])
    files = [*inputs, sim.image_path('func'), *sim.rtl_sources(),
             TB/'nscscc_tb.sv', TB/'profile.svh', TB/'soc_debug_stubs.sv', Path(sim.__file__),
             *sorted((TB/'compare').rglob('*')), *sorted(Path(__file__).parent.glob('*.*')),
             sim.CROSSBAR/'sim/axi_crossbar_2x3.v', *sim.CROSSBAR.glob('gen/*/hdl/*_vl_rfs.v'),
             *sim.CROSSBAR.glob('gen/*/simulation/fifo_generator_vlog_beh.v'),
             *sim.CROSSBAR.glob('gen/*/hdl/*.vh'), *LA.glob('*.v'), *LA.glob('*.h'),
             *[image_path(*c[:3]) for c in cases]]
    info = dict(rtl_baseline=git(ROOT,'rev-parse','a21cecf'),openla500=PIN,
                chiplab=git(sim.CHIP,'rev-parse','HEAD'),suites=suites,pairs=len(cases),official_opt=official_opt,
                gcc=subprocess.check_output([images.PREFIX+'gcc','--version'],text=True).splitlines()[0],
                modes=dict(default=[85,30],slow=[170,60],fast='RUN_PERF_NO_DELAY'),
                cpu_period_ns=11,system_period_ns=10)
    if 'embench' in suites:
        repo = images.EMBENCH
        if (repo/'.git').exists():
            info['embench'] = git(repo,'rev-parse','HEAD')
            require(info['embench'] == git(repo,'rev-parse','embench-1.0^{commit}'), 'Unexpected Embench version')
        for d in ['support',*[f'src/{n}' for n in images.EMBENCH_NAMES]]:
            files.extend((repo/d).glob('*.[ch]'))
    info['models'] = [json.loads((model_dir(cpu,mode)/'build.json').read_text())
                      for cpu,mode in [('openla500','func'),*((c,m) for c in CPUS for m in MEM)]]
    (REPORT/'experiment.json').write_text(json.dumps(info,indent=2)+'\n')
    (REPORT/'inputs.sha256').write_text(''.join(
        f'{digest(p)}  {p.relative_to(ROOT)}\n' for p in sorted(set(files)) if p.is_file()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--suite',nargs='+',choices=SUITES,default=SUITES[:3])
    parser.add_argument('--official-opt', choices=OFFICIAL_OPTS, default='round20')
    args = parser.parse_args()
    check_open()
    require(not git(sim.CHIP,'status','--porcelain','--untracked-files=no'), 'ChipLab changed')
    require(not git(ROOT,'diff','--name-only','a21cecf','--','src'), 'RTL changed')
    model('openla500','func')
    sim.parse_log('func',OUT/'func.log')
    cases = [c for suite in args.suite for c in combinations(suite,None,images.OPTS,MEM,args.official_opt)]
    expected = dict(official=60, micro=126, apps=72, embench=72)
    require(len(cases)==sum(expected[s] for s in args.suite),'Incomplete case list')
    rows, records, errors = [], [], []
    for case in cases:
        try:
            row, raw = load_pair(case)
            rows.append(row)
            records.extend(raw)
        except (ValueError,KeyError,OSError) as exc:
            errors.append(f'{case} {exc}')
    if errors:
        raise SystemExit('\n'.join(errors))
    compare(rows)
    summaries = list(aggregate(rows))
    REPORT.mkdir(parents=True,exist_ok=True)
    write_table(REPORT/'pairs.csv',rows)
    keys = list(dict.fromkeys(k for record in records for k in record))
    write_table(REPORT/'counters.csv',[{k:r.get(k,'') for k in keys} for r in records])
    write_table(REPORT/'groups.csv',summaries)
    if 'official' in args.suite:
        write_table(REPORT/'reference.csv',list(reference(rows)))
    provenance(cases,args.suite,args.official_opt)
    with zipfile.ZipFile(REPORT/'logs.zip','w',compression=zipfile.ZIP_DEFLATED) as archive:
        for path in [OUT/'func.log',*[dest(c,cpu).with_suffix('.log') for c in cases for cpu in CPUS]]:
            archive.writestr(str(path.relative_to(OUT)),path.read_bytes().replace(str(ROOT).encode(),b'.'))
    from dashboard import render
    render(rows, REPORT/'index.html')
    for g in summaries:
        print(f"{g['suite']:10s} {g['opt']:5s} {g['mode']:7s} {g['n']:2d}  "
              f"GM {g['speedup']:.4f}x, min {g['minimum']:.4f}x ({g['worst']}), slower {g['slower']}")
    print(f'{len(rows)} validated pairs, {len(records)} CPU runs, 58 functional checks')


if __name__ == '__main__':
    main()
