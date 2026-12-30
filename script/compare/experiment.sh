#!/usr/bin/env bash
# Rebuild from clean dependencies, with the same 4-simulation ceiling for all suites.
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=script/compare
out=build/compare
official_opt=${OFFICIAL_OPT:-round20}
python3 "$dir/deps.py" "$@"
python3 "$dir/check_apps.py"
python3 "$dir/images.py"
python3 "$dir/model.py" openla500 func
"$out/models/openla500/func/Vnscscc_tb" "+image=$PWD/chiplab/software/examples/nscscc_func/obj/main.bin" \
    +max_cycles=20000000 > "$out/func.log"
for cpu in openla500 ours; do
    for mode in default fast slow; do
        python3 "$dir/model.py" "$cpu" "$mode"
        python3 "$dir/optimize.py" "$cpu" "$mode"
    done
done
suites=(official apps micro)
if [[ -d "$out/deps/embench/src" ]]; then
    suites+=(embench)
fi
python3 "$dir/run.py" --suite "${suites[@]}" --official-opt "$official_opt" -j4
python3 "$dir/probe.py"
python3 "$dir/report.py" --suite "${suites[@]}" --official-opt "$official_opt"
python3 "$dir/verify.py"
