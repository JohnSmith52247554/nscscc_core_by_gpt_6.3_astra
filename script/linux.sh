#!/usr/bin/env bash
# Boot the distribution's kernel and initramfs on the same core_top used for FPGA.
set -euo pipefail
cd "$(dirname "$0")/.."
out="${LINUX_BUILD:-$PWD/build/linux}"
mkdir -p "$out/image"
cp -p chiplab/software/examples/linux/{start.S,init_5f.txt,init_8f.txt,regdef.h,convert.c,vmlinux,script.sh} "$out/image/"
(cd "$out/image" && bash -e script.sh)
sha256sum src/*.sv tb/linux* "$out"/image/{vmlinux,obj/rom.vlog} > "$out/inputs.sha256"
verilator --version
verilator -cc --exe --build -j "${JOBS:-8}" -O3 --top-module linux_tb \
    --Mdir "$out/obj" -Isrc -Wno-fatal -CFLAGS "-O3 -march=native" \
    src/*.sv tb/linux_tb.sv "$PWD/tb/linux.cpp" > "$out/compile.log" 2>&1 || {
        tail -100 "$out/compile.log" >&2
        exit 1
    }
"$out/obj/Vlinux_tb" "$out/image/obj/rom.vlog" "${1:-10000000000}" \
    2> >(tee "$out/status.log" >&2) | tee "$out/uart.log"
