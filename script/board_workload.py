#!/usr/bin/env python3
"""Recheck two large outliers with the board workload on the original SRAM models."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import sys

import sim
sys.path.insert(0, str(Path(__file__).resolve().parent / 'compare'))
import run

OUT = sim.BUILD / 'board-workload'
TESTS = ('stream_copy', 'dhrystone')


def link(cpu):
    run.model(cpu, 'default')
    model = run.model_dir(cpu, 'default')
    makefile = (model / (sim.BIN + '.mk')).read_text()
    include = Path(re.search(r'^VERILATOR_ROOT\s*=\s*(.*)$', makefile, re.M)[1]) / 'include'
    subprocess.run(['g++', '-std=c++20', '-O2', '-DVL_TIME_CONTEXT', f'-I{include}',
                    f'-I{include}/vltstd', f'-I{model}', sim.TB / 'board_workload.cpp',
                    model / 'verilated.o', model / 'verilated_threads.o', model / 'verilated_timing.o',
                    model / (sim.BIN + '__ALL.a'), '-pthread', '-latomic', '-o', OUT / cpu], check=True)


def measure(pair):
    cpu, bench = pair
    img = sim.image_path(bench, stock=True)
    call, timer = sim.timer_pcs(img)
    log = OUT / (bench + '-' + cpu + '.log')
    with log.open('w') as f:
        subprocess.run([OUT / cpu, f'+image={img}', '+max_cycles=30000000',
                        f'+call_pc={call}', f'+timer_pc={timer}'], stdout=f, stderr=subprocess.STDOUT,
                       cwd=OUT, check=True)
    result = sim.parse_log(bench, log, stock=True)
    result.update(run.records(log.read_text(errors='replace'), 'BUS', 1))
    print(bench, cpu, result, flush=True)
    return result


if __name__ == '__main__':
    run.check_open()
    OUT.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(link, run.CPUS))
        pairs = [(cpu, name) for name in TESTS for cpu in run.CPUS]
        results = dict(zip(pairs, pool.map(measure, pairs)))
    for name in TESTS:
        ref, ours = (results[cpu, name] for cpu in ('openla500', 'ours'))
        if any(ref[k] != ours[k] for k in ('path', 'instructions', 'segments')):
            raise ValueError(f'Inconsistent instruction stream: {name}')
        print(name, 'projected ratio', ref['cycles'] / ours['cycles'] * 137.5 / sim.REFERENCE_MHZ)
