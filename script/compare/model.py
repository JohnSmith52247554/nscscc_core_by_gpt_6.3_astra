"""Compile the two competition SoCs in isolated build directories."""
import argparse
import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sim

ROOT = sim.ROOT
OUT = sim.BUILD / 'compare'
DEPS = OUT / 'deps'
LA = DEPS / 'open-la500'
PIN = 'aa3bde1f3e720e71c2c78d6b81930d797b810149'
CPUS = ['openla500', 'ours']
MEM = ['default', 'fast', 'slow']
TB, SOC, SRC = sim.TB, sim.SOC, sim.SRC


def git(repo, *args):
    return subprocess.check_output(['git', '-C', repo, *args], text=True).strip()


def check_open():
    if git(LA, 'rev-parse', 'HEAD') != PIN or git(LA, 'status', '--porcelain', '--untracked-files=all'):
        raise ValueError('Need clean OpenLA500 ' + PIN)
    if git(sim.CHIP, 'rev-parse', 'HEAD:IP/myCPU') != PIN:
        raise ValueError('Unexpected ChipLab CPU version')


def model_dir(cpu, mode):
    return OUT / 'models' / cpu / mode


def files(cpu):
    if cpu == 'ours':
        return sorted(SRC.glob('*.sv'))
    return [*sorted(LA.glob('*.v')), SOC / 'ram_wrap/cache_sram.v']


def fingerprint(cpu):
    return sim.digest([Path(__file__), Path(sim.__file__), TB / 'nscscc_tb.sv',
                       TB / 'soc_debug_stubs.sv', TB / 'compare/monitor.svh',
                       SOC / 'soc_config.vh', SOC / 'ram_wrap/axi_wrap_ram.v',
                       *files(cpu), *(LA.glob('*.h') if cpu == 'openla500' else
                                      [TB / 'profile.svh', *SRC.glob('*.svh'), *SRC.glob('*.vh')])])


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError('ChipLab/TB changed: ' + old)
    return text.replace(old, new)


def instrument(cpu, perf):
    text = (TB / 'nscscc_tb.sv').read_text()
    if cpu == 'openla500':
        first = text.index('        if (dut.u_cpu.retire0)')
        end = text.index('        if (completed)', first)
        text = text[:first] + '''        if (dut.u_cpu.commit_inst)
            commit(dut.u_cpu.debug0_wb_pc, dut.u_cpu.debug0_wb_inst);
''' + text[end:]
    if perf:
        decl = (TB / 'compare/monitor.svh').read_text()
        sample, finish = 'sample_bus();', 'finish_compare();'
        if cpu == 'ours':
            decl += (TB / 'profile.svh').read_text()
            sample += ' sample_issue();'
            finish += ' finish_profile();'
        text = replace_once(text, '    // Observe committed', decl + '\n    // Observe committed')
        text = replace_once(text, '        cycles++;', '        cycles++; ' + sample)
        text = replace_once(text, '        retired++;', """        retired++;
        if (measuring) path_hash = (path_hash ^ {pc,ins}) * 64'h100000001b3;""")
        text = replace_once(text, '            if (timer_sum !=', '            ' + finish + '\n            if (timer_sum !=')
    return text


def build(cpu, mode, jobs):
    if cpu == 'openla500':
        check_open()
    out = model_dir(cpu, mode)
    staged = out / 'stage'
    staged.mkdir(exist_ok=True, parents=True)
    (staged / 'nscscc_tb.sv').write_text(instrument(cpu, mode != 'func'))
    ram = (SOC / 'ram_wrap/axi_wrap_ram.v').read_text()
    if mode == 'slow':
        for ch, val in [('R', 85), ('B', 30)]:
            key = f'localparam {ch}_Delay_Multiple   = '
            ram = replace_once(ram, key+str(val)+';', key+str(2*val)+';')
    (staged / 'ram_wrap').mkdir(exist_ok=True)
    (staged / 'ram_wrap/axi_wrap_ram.v').write_text(ram)
    for path in [TB / 'soc_debug_stubs.sv', *(SOC / name for name in
                  ['config.h','AMBA','CONFREG','soc_config.vh','soc_top.v','uart_debug','ram_wrap/fpga_sram_dp.v'])]:
        link = staged / ('soc_debug_stubs.sv' if path.parent == TB else path.relative_to(SOC))
        if not link.is_symlink():
            link.symlink_to(path)
    # Reuse ChipLab's exact AXI interconnect, config, flags and source list.
    sim.TB = sim.SOC = staged
    sim.SRC = LA if cpu == 'openla500' else SRC
    sim.rtl_sources = lambda: files(cpu)
    args = SimpleNamespace(mode='func' if mode == 'func' else 'perf', no_delay=mode=='fast',jobs=jobs)
    sim.build(args, out)
    manifest = out / 'build.json'
    info = json.loads(manifest.read_text())
    info.update(cpu=cpu, mode=mode, inputs=fingerprint(cpu), chiplab=git(sim.CHIP,'rev-parse','HEAD'),
                verilator=subprocess.check_output(['verilator','--version'],text=True).strip())
    manifest.write_text(json.dumps(info,indent=2)+'\n')


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('cpu',choices=CPUS)
    p.add_argument('mode',choices=['func',*MEM])
    p.add_argument('-j',type=int,default=8)
    a = p.parse_args()
    build(a.cpu,a.mode,a.j)
