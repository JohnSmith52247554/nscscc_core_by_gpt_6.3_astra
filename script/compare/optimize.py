"""Recompile only Verilator's generated host code, without touching RTL."""
import argparse
import json
import subprocess

from model import CPUS, MEM, model_dir, sim


def optimize(cpu, mode, jobs):
    d = model_dir(cpu, mode)
    path = d / 'build.json'
    info = json.loads(path.read_text())
    with (d / 'opt.log').open('w') as output:
        subprocess.run(['make', '-j', str(jobs), '-f', sim.BIN + '.mk', '-B',
                        'OPT_FAST=-O3 -march=native', 'OPT_GLOBAL=-O3 -march=native'],
                       cwd=d, stdout=output, stderr=subprocess.STDOUT, check=True)
    info['binary'] = sim.digest([d / sim.BIN])
    info['host'] = '-O3 -march=native'
    path.write_text(json.dumps(info, indent=2) + '\n')


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('cpu',choices=CPUS)
    p.add_argument('mode',choices=MEM)
    p.add_argument('-j',type=int,default=8)
    a = p.parse_args()
    optimize(a.cpu,a.mode,a.j)
