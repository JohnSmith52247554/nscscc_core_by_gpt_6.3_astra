#!/usr/bin/env python3
"""Stage or reproduce the 20-round simulation images without changing ChipLab."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CHIP = ROOT / 'chiplab'
OUT = ROOT / 'build/perf20'
REPORT = ROOT / 'reports/perf20'
ARCHIVE = REPORT / 'images.zip'
MANIFEST = REPORT / 'images.json'
BENCHES = tuple('''bitcount bubble_sort coremark crc32 dhrystone quick_sort select_sort sha
stream_copy stringsearch fireye_A0 fireye_B2 fireye_C0 fireye_D1 fireye_I2 inner_product
lookup_table loop_induction my_memcmp minmax_sequence'''.split())
NAMES = (*BENCHES, 'allbench')
PREFIX = 'loongarch32r-linux-gnusf-'
GCC_DIR = 'loongson-gnu-toolchain-8.3-x86_64-loongarch32r-linux-gnusf-v2.0'
PERF = 'software/examples/nscscc_perf'
BIN = 'inst_data.bin'
DEFINES = {'LOOPTIMES': 20, 'SIMU_FLAG': 0, 'LOOPTIMES_fireye_A0': 1, 'LOOPTIMES_fireye_C0': 4}
_LOCK = threading.Lock()


def rounds(name):
    return DEFINES.get('LOOPTIMES_' + name, DEFINES['LOOPTIMES'])


def segments(name):
    if name == 'stringsearch':
        return 57 * rounds(name)
    return rounds(name) if name in ('crc32', 'sha') else 1


def sha(data):
    return hashlib.sha256(data).hexdigest()


def atomic_write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data)
        os.chmod(f.name, 0o644)
    os.replace(f.name, path)


def image_path(name):
    """Return a verified image and stage its two timer functions alongside it."""
    if name not in NAMES:
        raise ValueError(f'Unknown NSCSCC image {name!r}')
    with _LOCK:
        info = json.loads(MANIFEST.read_bytes())
        record = info['images'][name]
        packed = ARCHIVE.read_bytes()
        if info['defines'] != DEFINES or sha(packed) != info['archive_sha256']:
            raise ValueError('Wrong perf20 image archive')
        with zipfile.ZipFile(io.BytesIO(packed)) as z:
            for filename, key in [('test.s', 'listing_sha256'), (BIN, 'sha256')]:
                path = OUT / name / filename
                if path.is_file() and sha(path.read_bytes()) == record[key]:
                    continue
                data = z.read(f'{name}/{filename}')
                if sha(data) != record[key]:
                    raise ValueError(f'Wrong digest for {name}/{filename}')
                atomic_write(path, data)
    return OUT / name / BIN


def timer_listing(path):
    parts = list(re.finditer(rb'(?ms)^[a-f0-9]+ <(get_count|get_confreg_clock_count)>:\n'
                             rb'.*?(?=^[a-f0-9]+ <[^>]+>:\n)', path.read_bytes()))
    if sorted(m[1] for m in parts) != [b'get_confreg_clock_count', b'get_count']:
        raise ValueError(f'Missing or ambiguous timer symbols in {path}')
    return b''.join(m[0] for m in parts)


def build(work):
    gcc = shutil.which(PREFIX + 'gcc')
    pico = Path(os.environ.get('PICOLIBC_DIR', CHIP / 'toolchains/picolibc')).resolve()
    if not gcc or not (pico / 'lib/libc.a').is_file():
        raise ValueError(f'Add {PREFIX}gcc to PATH and set PICOLIBC_DIR to a picolibc tree')
    commit = subprocess.check_output(['git', '-C', CHIP, 'rev-parse', 'HEAD'], text=True).strip()
    src = subprocess.check_output(['git', '-C', CHIP, 'archive', commit, 'software/bsp',
                                   PERF, f':(exclude){PERF}/obj'])
    subprocess.run(['tar', '-xf', '-', '-C', work], input=src, check=True)
    tools = work / 'toolchains'
    tools.mkdir()
    (tools / GCC_DIR).symlink_to(Path(gcc).resolve().parents[1])
    (tools / 'picolibc').symlink_to(pico)
    header = work / PERF / 'machine.h'
    text = header.read_text()
    for old, new in [('#define LOOPTIMES 10', '#define LOOPTIMES 20'),
                     ('#define SIMU_FLAG          (* (volatile unsigned *)  SIMU_FLAG_ADDR)',
                      '#define SIMU_FLAG 0')]:
        if text.count(old) != 1:
            raise ValueError(f'Unexpected machine.h: {old}')
        text = text.replace(old, new)
    header.write_text(text)
    for key, value in DEFINES.items():
        if f'#define {key} {value}' not in text.splitlines():
            raise ValueError(f'Unexpected value of {key} in machine.h')
    with (OUT / 'make.log').open('w') as log:
        subprocess.run(['make', '-j1', 'all', f'CROSS_COMPILE={PREFIX}'], cwd=work / PERF,
                       check=True, stdout=log, stderr=subprocess.STDOUT)
    pico_header = (pico / 'include/picolibc.h').read_text()
    libs = [pico / 'lib' / f'lib{x}.a' for x in ['c', 'm', 'g', 'semihost']]
    libs.append(Path(subprocess.check_output([gcc, '-print-libgcc-file-name'], text=True).strip()))
    return dict(chiplab=commit, machine_h_sha256=sha(header.read_bytes()), defines=DEFINES,
                compiler=subprocess.check_output([gcc, '--version'], text=True).splitlines()[0],
                picolibc=re.search(r'#define _PICOLIBC_VERSION "([^"]+)"', pico_header)[1],
                libraries={p.name: sha(p.read_bytes()) for p in libs})


def reproduce(pack, compare):
    OUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT) as tmp:
        work = Path(tmp)
        info = build(work)
        obj = work / PERF / 'obj'
        info['images'] = {}
        packed = io.BytesIO()
        with zipfile.ZipFile(packed, 'w') as z:
            for name in NAMES:
                binary = (obj / name / BIN).read_bytes()
                listing = timer_listing(obj / name / 'test.s')
                if compare and binary != (compare / name / BIN).read_bytes():
                    raise ValueError(f'Rebuild disagrees with {compare / name / BIN}')
                info['images'][name] = dict(sha256=sha(binary), listing_sha256=sha(listing),
                                            size=len(binary))
                for filename, data in [(BIN, binary), ('test.s', listing)]:
                    z.writestr(zipfile.ZipInfo(f'{name}/{filename}'), data, zipfile.ZIP_DEFLATED)
        info['archive_sha256'] = sha(packed.getvalue())
        if pack:
            atomic_write(ARCHIVE, packed.getvalue())
            atomic_write(MANIFEST, (json.dumps(info, indent=2) + '\n').encode())
        elif info['images'] != json.loads(MANIFEST.read_bytes())['images']:
            raise ValueError('Rebuilt binaries or timer listings disagree with images.json')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('stage', 'rebuild', 'pack'))
    parser.add_argument('--compare', type=Path, help='compare all rebuilt images with this obj/ directory')
    args = parser.parse_args()
    if args.action == 'stage' and args.compare:
        parser.error('--compare requires rebuild or pack')
    if args.action != 'stage':
        reproduce(args.action == 'pack', args.compare)
    for name in NAMES:
        image_path(name)
    print(f'{args.action}: {len(NAMES)} verified images in {OUT}')
