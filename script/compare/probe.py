"""Check 256 KiB dependent-load sensitivity to the permutation and initial cache state."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import resource
import tempfile
from types import SimpleNamespace
import zipfile

from model import CPUS, OUT, ROOT, check_open
from report import REPORT, digest, images, load_pair, require, write_table
from run import dest, image_path, run_one

# All multipliers are 1 mod 4, and increments are odd. Check every orbit,
# including the exact number of distinct cache lines visited in 4,095 steps.
PARAMS = [(1664525,1013904223), (1103515245,12345), (22695477,1), (134775813,1), (214013,2531011)]


def permutation(a, b):
    p, seen = 0, set()
    for step in range(65536):
        if step == 4095:
            final = p
            visited = [len({i//n for i in seen}) for n in (4,16)]
        seen.add(p)
        p = (a*p+b) % 65536
    require(len(seen)==65536 and p==0 and final!=0,'Expected full cycle')
    return final, visited


def prepare():
    cases = {}
    src = images.TB/'micro/chase_256k.c'
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        objects = images.runtime_objects(Path(tmp))
        for j,(a,b) in enumerate(PARAMS):
            final,(small,large) = permutation(a,b)
            for sweep in (0,1):
                name = f'walk{j}_read{sweep}'
                sources = [f'-DMULTIPLIER={a}u',f'-DINCREMENT={b}u',f'-DFINAL_INDEX={final}']
                if sweep:
                    sources.append('-DREAD_SWEEP')
                images.build(name,'O2',objects,[*sources,src])
                case = ('probe',name,'O2','default')
                if (j,sweep)==(0,0):
                    baseline = ('micro','chase_256k','O2','default')
                    require(digest(image_path(*case[:3]))==digest(image_path(*baseline[:3])),
                            'Control binary changed')
                    case = baseline
                for mode in ('default','fast'):
                    cases[(*case[:3],mode)] = dict(orbit=j,multiplier=a,increment=b,read_sweep=sweep,
                                                  lines16=small,lines64=large,final_index=final)
    return cases


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--build-only',action='store_true')
    args = p.parse_args()
    check_open()
    cases = prepare()
    if args.build_only:
        return
    resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    options = SimpleNamespace(force=False,max_cycles=250000000)
    with ThreadPoolExecutor(max_workers=4) as workers:
        futures = [workers.submit(run_one,c,cpu,options) for c in cases for cpu in CPUS]
        for f in futures:
            f.result()
    rows = []
    REPORT.mkdir(exist_ok=True,parents=True)
    with zipfile.ZipFile(REPORT/'probe.zip','w',compression=zipfile.ZIP_DEFLATED) as z:
        for c, params in cases.items():
            r, (other, ours) = load_pair(c)
            row = dict(**params, **r, dbusy=ours['dbusy'],d_miss=ours['d_miss'],wb=ours['wb'])
            print(c[1], c[3], '%.6fx'%row['speedup'],ours['cycles'],other['cycles'])
            rows.append(row)
            for cpu in CPUS:
                path = dest(c,cpu).with_suffix('.log')
                z.writestr(f'{c[1]}/{c[3]}/{cpu}.log',path.read_bytes().replace(str(ROOT).encode(),b'.'))
    write_table(REPORT/'probe.csv',rows)


if __name__ == '__main__':
    main()
