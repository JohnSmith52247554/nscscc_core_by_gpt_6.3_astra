#!/usr/bin/env bash
# Optional lab tests 1..81, independent of the NSCSCC test configuration.
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")/.."
tests="$PWD/chiplab/software/examples/func/func_src"
out="$PWD/build/extfunc"
mkdir -p "$out"
stage=$(mktemp -d "$out/asm.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cp -R "$tests/include" "$stage/"
# Apply the full lab configuration and actual cache geometry in a private
# include tree. Leave all ChipLab sources and generated objects untouched.
cat >> "$stage/include/lab_config.h" <<'CONFIG'

#undef TEST9
#define TEST9 1
CONFIG
cat >> "$stage/include/test_define.h" <<'CONFIG'

#undef WAY
#define WAY 4
#undef OFFSET
#define OFFSET 6
CONFIG
(
    cd "$stage"
    flags=(-c -Iinclude -nostdinc -nostdlib -D_KERNEL -fno-builtin -D__loongarch32
           -DMEMSTART=0x10000000 -DMEMSIZE=0x04000 -DCPU_COUNT_PER_US=1000 -DEXP=19)
    loongarch32r-linux-gnusf-gcc "${flags[@]}" -DGUEST "$tests"/inst/*.S
    loongarch32r-linux-gnusf-ar rcs libinst.a ./*.o
    loongarch32r-linux-gnusf-gcc "${flags[@]}" "$tests/start.S" "$tests/init.S"
    loongarch32r-linux-gnusf-ld start.o init.o libinst.a -T "$tests/bin.lds" -o "$out/main.elf"
    loongarch32r-linux-gnusf-objcopy -O binary -j .text "$out/main.elf" "$out/main.bin"
)
sha256sum src/*.sv tb/extfunc.cpp script/extfunc.sh build/extfunc/main.bin > "$out/inputs.sha256"
verilator -cc --exe --build -j "${JOBS:-4}" -O3 --top-module core_top \
    --Mdir "$out/obj" -Isrc src/*.sv "$PWD/tb/extfunc.cpp" > "$out/compile.log" 2>&1 || {
        tail -100 "$out/compile.log" >&2
        exit 1
    }
"$out/obj/Vcore_top" "$out/main.bin" 2>&1 | tee "$out/status.log"
