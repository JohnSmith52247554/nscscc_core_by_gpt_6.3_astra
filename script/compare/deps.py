"""Fetch upstream checkouts without editing ChipLab's submodules or installed Git settings."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from model import DEPS, LA, PIN, check_open, git

OFFICIAL = 'https://gitee.com/loongson-edu/open-la500.git'
MIRROR = 'https://github.com/loongson-community/open-la500.git'
EMBENCH = 'https://github.com/embench/embench-iot.git'
TAG = 'embench-1.0'


def checkout(target, rev, urls):
    if target.exists():
        if not (target / '.git').exists():
            raise ValueError(f'{target} exists but is not a checkout. Leaving it intact.')
        if git(target,'rev-parse','HEAD') != git(target,'rev-parse',rev+'^{commit}'):
            raise ValueError(f'Expected {rev} at {target}. Leaving it intact.')
        if git(target,'status','--porcelain','--untracked-files=all'):
            raise ValueError(f'Dirty dependency {target}')
    else:
        for url in urls:
            with tempfile.TemporaryDirectory(dir=DEPS) as tmp:
                clone = Path(tmp) / 'clone'
                try:
                    subprocess.run(['git','clone','--no-hardlinks','--no-checkout',url,clone],
                                   check=True,env=dict(os.environ,GIT_TERMINAL_PROMPT='0'),timeout=180)
                    git(clone,'checkout','--detach',rev)
                except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                    continue
                clone.rename(target)
                break
        else:
            raise RuntimeError(f'Cannot obtain {target.name} at {rev}. Supply a local Git checkout.')
    print(target.name,git(target,'rev-parse','HEAD'))


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--open-from',type=Path,help='Local clone of the upstream repository')
    p.add_argument('--embench',action='store_true',help='Also fetch the Embench 1.0 sources')
    p.add_argument('--embench-from',type=Path)
    args = p.parse_args()
    DEPS.mkdir(exist_ok=True,parents=True)
    checkout(LA,PIN,[args.open_from] if args.open_from else [OFFICIAL,MIRROR])
    check_open()
    if args.embench or args.embench_from:
        checkout(DEPS/'embench',TAG,[args.embench_from or EMBENCH])
