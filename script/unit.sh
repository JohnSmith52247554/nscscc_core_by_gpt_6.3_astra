#!/usr/bin/env bash
# Run the fast unit-level checks independently of ChipLab and Vivado.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/unit
if (( $# == 0 )); then
    set -- decoder predictor spec frontend icache muldiv axi_master dcache stream_read memory privileged privileged_serial
fi
for unit in "$@"; do
    case "$unit" in
        decoder|predictor|spec|frontend|icache|muldiv|axi_master|dcache|stream_read|memory|privileged|privileged_serial) ;;
        *) echo "Unknown unit: $unit" >&2; exit 2 ;;
    esac
    top=${unit}_tb
    files=("src/$unit.sv" "tb/$top.sv")
    opts=()
    if [[ "$unit" == privileged_serial ]]; then
        top=privileged_tb
        files=(src/privileged.sv tb/privileged_tb.sv)
        opts=("-GSERIALIZED=1'b1")
    fi
    if [[ "$unit" == memory ]]; then
        files=(src/dcache.sv src/stream_read.sv "tb/$top.sv")
    fi
    if [[ "$unit" == spec ]]; then
        files=(src/predictor.sv "tb/$top.sv")
    fi
    if [[ "$unit" == frontend ]]; then
        files+=(src/icache.sv src/predictor.sv)
    fi
    if [[ "$top" == privileged_tb || "$unit" == frontend || "$unit" == spec ]]; then
        # Icarus lacks support for unpacked arrays of packed structs.
        out=build/unit/$unit
        mkdir -p "$out"
        verilator --binary --timing --assert --timescale 1ns/1ps --top-module "$top" \
            -j 2 --Mdir "$out" "${opts[@]}" "${files[@]}" > "$out/compile.log" 2>&1 ||
            { tail -40 "$out/compile.log" >&2; exit 1; }
        "$out/V$top"
    else
        verilator --lint-only --timing --timescale 1ns/1ps --top-module "$top" "${files[@]}"
        iverilog -g2012 -s "$top" -o "build/unit/$top" "${files[@]}"
        vvp "build/unit/$top"
    fi
done
echo "Unit tests passed ($#)."
