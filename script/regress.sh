#!/usr/bin/env bash
# A full run from a pristine checkout. Background Linux uses one simulation
# slot, plus at most three NSCSCC simulations. Vivado uses its default recipes.
set -euo pipefail
cd "$(dirname "$0")/.."
mhz=
target=()
usage="Usage: script/regress.sh CPU_MHz [--original-target]"
for arg in "$@"; do
    case "$arg" in
        --original-target) target=(--original-target) ;;
        -h|--help) echo "$usage"; exit 0 ;;
        *) [[ -z "$mhz" && "$arg" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
               { echo "$usage" >&2; exit 2; }
           mhz=$arg ;;
    esac
done
[[ -n "$mhz" ]] || { echo "$usage" >&2; exit 2; }
mkdir -p build
logs=$(mktemp -d "$PWD/build/regress-XXXXXX")
echo "Logs: $logs"
verilator --lint-only --top-module core_top src/*.sv
script/unit.sh >"$logs/unit.log" 2>&1
script/pipeline.sh $(seq 1 128) >"$logs/pipeline.log" 2>&1
script/loop_buffer.sh >"$logs/loop-buffer.log" 2>&1
script/extfunc.sh >"$logs/extfunc.log" 2>&1
script/vivado.sh impl "$mhz" >"$logs/implementation.log" 2>&1 &
implementation=$!
LINUX_BUILD="$logs/linux" script/linux.sh >"$logs/linux.log" 2>&1 &
kernel=$!
# Always collect the two long-running jobs if a simulator fails.
finish() {
    wait "$kernel" || true
    wait "$implementation" || true
}
trap finish EXIT
script/sim.py build func
script/sim.py run func | tee "$logs/func.log"
script/sim.py build perf
script/sim.py run perf -j 3 | tee "$logs/perf.log"
script/allbench.py -j 2 >"$logs/allbench.log" 2>&1
script/vivado.sh func "$mhz" >"$logs/xsim.log" 2>&1
wait "$kernel" || { tail "$logs/linux.log"; exit 1; }
wait "$implementation" || { tail "$logs/implementation.log"; exit 1; }
trap - EXIT
# This is a separate model with cycle counters. Require identical timing
# windows before adding its measurements to the release.
script/profile_perf.py build
script/profile_perf.py run -j 4 >"$logs/profile.md"
get_project_dir() { sed -n '1s/^Vivado build: //p' "$1"; }
crosscheck=()
if [[ ${XSIM_PERF:-1} == 1 ]]; then
    script/vivado.sh perf "$mhz" all >"$logs/xsim-perf.log" 2>&1
    crosscheck=(--xsim-perf "$(get_project_dir "$logs/xsim-perf.log")")
fi
script/evidence.py "${target[@]}" "${crosscheck[@]}" --unit "$logs/unit.log" \
    --pipeline "$logs/pipeline.log" --loop-buffer "$logs/loop-buffer.log" \
    --profile build/sim-profile/profile.csv --impl "$(get_project_dir "$logs/implementation.log")" \
    --xsim "$(get_project_dir "$logs/xsim.log")" --linux "$logs/linux"
