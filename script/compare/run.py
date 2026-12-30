"""Paired Verilator experiments. Each worker runs one CPU at a time."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import csv
import functools
import hashlib
import json
import re
import resource
import subprocess
import time

import images
from model import CPUS, MEM, OUT, ROOT, TB, check_open, fingerprint, git, model_dir, sim

SUITES = ['official', 'micro', 'apps', 'embench']
RESULTS = OUT / 'runs'
OFFICIAL_OPTS = ('round20', 'stock')


def workloads(suite, official_opt='round20'):
    if suite == 'official':
        if official_opt not in OFFICIAL_OPTS:
            raise ValueError(f'Unknown official workload {official_opt}')
        return list(sim.reference(stock=official_opt == 'stock'))
    if suite == 'embench':
        return list(images.EMBENCH_NAMES)
    return sorted(p.stem for p in (TB/'compare'/suite).glob('*.c'))


def combinations(suite, names, opts, modes, official_opt='round20'):
    for mode in modes:
        for opt in ([official_opt] if suite == 'official' else opts):
            for name in workloads(suite, official_opt):
                if not names or name in names:
                    yield (suite,name,opt,mode)


def image_path(suite, name, opt):
    if suite == 'official':
        return sim.image_path(name, stock=opt == 'stock')
    return OUT/'images'/name/opt/'inst_data.bin'


def dest(case, cpu):
    return RESULTS / '/'.join(case) / cpu


@functools.lru_cache(None)
def model(cpu, mode):
    d = model_dir(cpu,mode)
    info = json.loads((d/'build.json').read_text())
    if (info['inputs'] != fingerprint(cpu) or info['binary'] != sim.digest([d/sim.BIN])
            or info['chiplab'] != git(sim.CHIP,'rev-parse','HEAD')
            or (info['cpu'],info['mode']) != (cpu,mode)):
        raise ValueError(f'Stale {cpu} {mode} model')
    return info['binary']


def records(text, label, count):
    lines = re.findall(r'^'+label+r' (.*)$', text, re.M)
    if len(lines) != count:
        raise ValueError(f'Expected {count} {label} lines, got {len(lines)}')
    return {k:int(v) for k,v in re.findall(r'(\w+)=(\d+)', ' '.join(lines))}


def parse(case, cpu, log):
    suite, name, opt, mode = case
    text = log.read_text(errors='replace')
    if suite == 'official':
        result = sim.parse_log(name, log, stock=opt == 'stock')
    else:
        result = records(text, 'RESULT', 1)
        if result['segments'] != 1 or 'Fatal' in text or 'Error' in text:
            raise ValueError('Program did not complete successfully')
        result['ipc'] = result['instructions'] / result['cycles']
    if not 0 < result['ipc'] <= (4 if cpu=='ours' else 1):
        raise ValueError('IPC out of range')
    result.update(records(text,'BUS',1))
    if result['soc_ticks'] != result.get('soc_count',result['soc_ticks']):
        raise ValueError('Program and TB clocks differ')
    if cpu=='ours':
        result.update(records(text,'ISSUE',4))
    return result


def run_one(case, cpu, args):
    suite,name,opt,mode = case
    image = image_path(suite,name,opt)
    signature = dict(suite=suite,bench=name,opt=opt,mode=mode,cpu=cpu,
                     model=model(cpu,mode),image=hashlib.sha256(image.read_bytes()).hexdigest())
    d = dest(case,cpu)
    d.parent.mkdir(parents=True,exist_ok=True)
    log, record = d.with_suffix('.log'), d.with_suffix('.json')
    if not args.force and record.exists() and log.exists():
        r = json.loads(record.read_text())
        if all(r.get(k)==v for k,v in signature.items()) and r == {**signature,**parse(case,cpu,log)}:
            return r
    record.unlink(missing_ok=True)
    call, timer = sim.timer_pcs(image)
    cmd = [model_dir(cpu,mode)/sim.BIN,f'+image={image}',f'+call_pc={call}',f'+timer_pc={timer}',
           f'+max_cycles={args.max_cycles}']
    if suite != 'official':
        cmd.append('+check_cr2')
    with log.open('w') as f:
        rc = subprocess.run(cmd,cwd=log.parent,stdout=f,stderr=subprocess.STDOUT,timeout=3600).returncode
    if rc:
        raise ValueError(f'{cpu} exited {rc} {log.read_text(errors="replace")[-300:]}')
    r = {**signature,**parse(case,cpu,log)}
    record.write_text(json.dumps(r,indent=2)+'\n')
    return r


def check_pair(case, ref, ours):
    for key in ['image','segments','instructions','path']:
        if ref[key] != ours[key]:
            raise ValueError(f'{key} mismatch {ref[key]} vs {ours[key]}')
    if case[0]=='official' and case[2]=='stock' and case[3]=='default':
        with (ROOT/'reports/stock/ipc.csv').open() as f:
            baseline = next(r for r in csv.DictReader(f) if r['bench']==case[1])
        for key in ['cycles','instructions']:
            if int(baseline[key]) != ours[key]:
                raise ValueError(f'{key} disagrees with the release')
    return ref['cycles']/ours['cycles']


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--suite',nargs='+',choices=SUITES,default=SUITES[:3])
    p.add_argument('--mode',nargs='+',choices=MEM,default=MEM)
    p.add_argument('--opt',nargs='+',choices=images.OPTS,default=images.OPTS)
    p.add_argument('--official-opt', choices=OFFICIAL_OPTS, default='round20')
    p.add_argument('--bench',nargs='+')
    p.add_argument('-j',type=int,default=4,choices=range(1,5))
    p.add_argument('--max-cycles',type=int,default=400000000)
    p.add_argument('--force',action='store_true')
    args = p.parse_args()
    resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    check_open()
    cases = list(dict.fromkeys(case for suite in args.suite
                 for case in combinations(suite, args.bench, args.opt, args.mode, args.official_opt)))
    if not cases or set(args.bench or []) - {c[1] for c in cases}:
        p.error('Unknown benchmark or empty suite')
    for mode in args.mode:
        for cpu in CPUS:
            model(cpu,mode)
    # Start long outliers first, so the other workers do not wait at the end.
    cases.sort(key=lambda c: (c[1] != 'fireye_D1', c[1] != 'fireye_A0'))
    failed = set()
    done = {}
    t0 = time.monotonic()
    with ThreadPoolExecutor(max_workers=args.j) as pool:
        futures = {pool.submit(run_one,c,cpu,args):(c,cpu) for c in cases for cpu in CPUS}
        for f in as_completed(futures):
            case,cpu = futures[f]
            label = '/'.join(case)
            try:
                data = done.setdefault(case,{})
                data[cpu] = f.result()
                if len(data)==2:
                    ratio = check_pair(case, data['openla500'],data['ours'])
                    print(f'{time.monotonic()-t0:7.1f}s {label} {ratio:.6f}x',flush=True)
            except Exception as e:
                failed.add(case)
                print(f'FAIL {label}/{cpu} {e}',flush=True)
    print(f'{len(cases)-len(failed)}/{len(cases)} valid pairs')
    if failed:
        raise SystemExit(1)


if __name__=='__main__':
    main()
