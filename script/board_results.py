#!/usr/bin/env python3
"""Recalculate the FPGA timings and both local projections using archived records."""
import argparse
import csv
import json
import math
from pathlib import Path
import re
from statistics import geometric_mean, median
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
REPORTS = ROOT / 'reports'
STOCK = REPORTS / 'stock'
BOARD = REPORTS / 'board'
README = ROOT / 'README.md'
BEGIN = '<!-- board-table -->'
END = '<!-- /board-table -->'


def check(condition, msg):
    if not condition:
        raise ValueError(msg)


def rows(file):
    with file.open(encoding='utf-8-sig', newline='') as stream:
        return list(csv.DictReader(stream))


def counts(text):
    match, = re.findall(r'^RESULT segments=(\d+) instructions=(\d+) cycles=(\d+)', text, re.M)
    return tuple(map(int, match))


def workload_results(freq):
    with ZipFile(BOARD / 'workload.zip') as z:
        for name in ('stream_copy', 'dhrystone'):
            samples = []
            for cpu in ('ours', 'openla500'):
                log = z.read(f'{name}-{cpu}.log').decode(errors='replace')
                check('SIMU_FLAG=0' in log and name.replace('_', ' ') + ' PASS!' in log,
                      f'Board workload not verified for {cpu} {name}')
                path, = re.findall(r'^BUS path=(\d+)', log, re.M)
                samples.append((path, *counts(log)))
            ours, ref = samples
            check(ours[:-1] == ref[:-1], f'Different executed paths for {name}')
            print(f'Board workload with simulated SRAM: {name} {freq * ref[-1] / ours[-1]:.6f}x')


def compare():
    score = json.loads((STOCK / 'score.json').read_text())
    freq = score['pll_mhz'] / score['reference_mhz']
    names = json.loads((STOCK / 'cases.json').read_text())['names']
    check(len(set(names)) == len(names) == 20, 'Expected 20 unique programs')
    cpus = ('ours', 'openla500')
    uploaded = {c: rows(BOARD / (c + '.csv')) for c in cpus}
    speed = rows(BOARD / 'speedup.csv')
    check(len(speed) == 21 and speed[-1]['bench'] == 'geomean', 'Missing geometric mean')
    independent = {r['bench']: r for r in rows(STOCK / 'pairs.csv')
                   if r['suite'] == 'official' and r['mode'] == 'default'}
    check(set(independent) == set(names), 'Inconsistent benchmark set')
    parts = re.split(r'^=== (\w+) ===\n', (STOCK / 'allbench.txt').read_text(), flags=re.M)
    combined = {'ours': dict(zip(parts[1::2], parts[2::2]))}
    with ZipFile(REPORTS / 'board-openla500-allbench.zip') as z:
        cases = json.loads(z.read('cases.json'))
        original = json.loads((STOCK / 'cases.json').read_text())
        check(all(cases[k] == original[k] for k in ('image', 'names', 'switches')),
              'Combined image or switch selection mismatch')
        combined['openla500'] = {b: z.read(b + '.log').decode(errors='replace') for b in names}
    for c in cpus:
        check([r['bench'] for r in uploaded[c]] == names, f'Wrong switch order for {c}')
    data = []
    for i, name in enumerate(names):
        ref = independent[name]
        check(speed[i]['bench'] == name, f'Wrong speedup row {i+1}')
        row = {'bench': name}
        for c in cpus:
            raw = uploaded[c][i]
            check(int(raw['id']) == i+1, f'Wrong id for {name}')
            for counter in ('cpu', 'soc'):
                value = int(raw[counter + '_ticks'])
                check(0 < value == int(raw[counter + '_hex'], 16), f'Bad {c} {name} {counter}')
            ticks = row[c] = int(raw['soc_ticks'])
            check(ticks == int(speed[i][c + '_soc_ticks']), f'Inconsistent SoC count for {name}')
            row[c+'_cpu'] = int(raw['cpu_ticks'])
            segments, instructions, cycles = counts(combined[c][name])
            check((segments, instructions) == (int(ref['segments']), int(ref['instructions'])),
                  f'Combined image instruction count mismatch for {name}')
            row[c+'_all'] = cycles
            row[c+'_factor'] = cycles / int(ref['ours_cycles' if c == 'ours' else 'open_cycles'])
        row['board'] = row['openla500'] / row['ours']
        row['stock'] = freq * int(ref['open_cycles']) / int(ref['ours_cycles'])
        row['allbench'] = freq * row['openla500_all'] / row['ours_all']
        check(abs(row['board'] - float(speed[i]['speedup'])) < 5.1e-10, f'Wrong ratio for {name}')
        data.append(row)
    gm = {key: geometric_mean(r[key] for r in data) for key in data[0] if key != 'bench'}
    check(abs(gm['board'] - float(speed[-1]['speedup'])) < 5.1e-10, 'Wrong board mean')
    check(math.isclose(gm['stock'], score['speedup']), 'Wrong simulation projection')
    workload_results(freq)
    return data, gm


def table(data, gm):
    lines = [BEGIN,
             '| 编号 | Benchmark | 自研核 SoC 计数 | OpenLA500 SoC 计数 | 实板加速比 | 独立镜像估算 | 合并镜像估算 | 实板相对独立估算 |',
             '|---:|---|---:|---:|---:|---:|---:|---:|']
    for i, r in enumerate(data + [gm], 1):
        if r is gm:
            prefix = '| | **几何平均** | — | — |'
        else:
            prefix = f"| {i} | {r['bench']} | {r['ours']:,} | {r['openla500']:,} |"
        lines.append(f"{prefix} **{r['board']:.4f}×** | {r['stock']:.4f}× | {r['allbench']:.4f}× | "
                     f"{r['board'] / r['stock'] - 1:+.2%} |")
    return '\n'.join(lines + [END])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--write-table', action='store_true', help='replace only the marked README table')
    args = parser.parse_args()
    data, gm = compare()
    print(f"FPGA {gm['board']:.9f}x, median {median(r['board'] for r in data):.6f}x")
    print(f"Independent {gm['stock']:.9f}x, allbench {gm['allbench']:.9f}x, "
          f"FPGA vs allbench {gm['board']/gm['allbench']-1:+.4%}")
    print(f"Allbench/independent cycles: ours {gm['ours_factor']:.6f}, OpenLA500 {gm['openla500_factor']:.6f}")
    print(f"Inner CPU timer cross-check: {gm['openla500_cpu']/gm['ours_cpu']*4.125:.6f}x")
    text = README.read_text()
    check(text.count(BEGIN) == text.count(END) == 1, 'Missing or duplicate README markers')
    expected = text[:text.index(BEGIN)] + table(data, gm) + text[text.index(END)+len(END):]
    if args.write_table:
        README.write_text(expected)
    else:
        check(text == expected, 'README benchmark table differs from board records')
