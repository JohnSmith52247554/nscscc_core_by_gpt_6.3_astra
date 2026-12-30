#!/usr/bin/env bash
# Run the fast unit-level checks independently of ChipLab and Vivado.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/unit
if (( $# == 0 )); then
    set -- decoder predictor frontend muldiv axi_master dcache stream_read privileged
fi
for unit in "$@"; do
    case "$unit" in
        decoder|predictor|frontend|muldiv|axi_master|dcache|stream_read|privileged) ;;
        *) echo "Unknown unit: $unit" >&2; exit 2 ;;
    esac
    top=${unit}_tb
    files=("src/$unit.sv" "tb/$top.sv")
    if [[ "$unit" == frontend ]]; then
        files+=(src/icache.sv src/predictor.sv)
    fi
    if [[ "$unit" == privileged || "$unit" == frontend ]]; then
        # Icarus lacks support for unpacked arrays of packed structs.
        out=build/unit/$unit
        mkdir -p "$out"
        verilator --binary --timing --assert --timescale 1ns/1ps --top-module "$top" \
            -j 2 --Mdir "$out" "${files[@]}" > "$out/compile.log" 2>&1 ||
            { tail -40 "$out/compile.log" >&2; exit 1; }
        "$out/V$top"
    else
        verilator --lint-only --timing --timescale 1ns/1ps --top-module "$top" "${files[@]}"
        iverilog -g2012 -s "$top" -o "build/unit/$top" "${files[@]}"
        vvp "build/unit/$top"
    fi
done
echo "Unit tests passed ($#)."
