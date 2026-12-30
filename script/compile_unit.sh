#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/unit/pipeline
mkdir -p "$out"
verilator --binary --timing --assert --timescale 1ns/1ps --top-module pipeline_tb \
    -j 4 --Mdir "$out" src/*.sv tb/pipeline_tb.sv >"$out/compile.log" 2>&1 ||
    { tail -30 "$out/compile.log" >&2; exit 1; }
