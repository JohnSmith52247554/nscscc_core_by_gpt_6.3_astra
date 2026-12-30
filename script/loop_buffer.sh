#!/usr/bin/env bash
# Directed retirement checks for loop replay, interrupt entry and ERTN.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/unit/loop_buffer
mkdir -p "$out"
verilator --binary --timing --assert --timescale 1ns/1ps --top-module loop_buffer_tb \
    -j 4 --Mdir "$out" src/*.sv tb/loop_buffer_tb.sv >"$out/compile.log" 2>&1 ||
    { tail -40 "$out/compile.log" >&2; exit 1; }
if [[ ${1:-} == --build-only ]]; then exit 0; fi
if (( $# )); then exec "$out/Vloop_buffer_tb" "$@"; fi
for shape in 0 1 2; do
    for store in 0 1; do
        for timing in 0 1 2 3 4; do
            "$out/Vloop_buffer_tb" "+shape=$shape" "+store=$store" "+timing=$timing"
        done
    done
    "$out/Vloop_buffer_tb" "+shape=$shape" +store=0 +timing=5
done
echo "Loop buffer tests passed (33)."
