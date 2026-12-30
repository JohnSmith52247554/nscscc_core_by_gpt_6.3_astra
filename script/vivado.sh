#!/usr/bin/env bash
# Run ChipLab in a disposable tree: create_project.tcl deletes its old project
# and upgrade_ip can rewrite source XCIs. Keep the original checkout pristine.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
action=${1:-project}
mhz=${2:-150}
bench=${3:-all}
case "$action" in
    project|crossbar|elab|impl|func|perf) ;;
    *) echo "usage: $0 {project|crossbar|elab|impl|func|perf} [MHz] [perf-bench ...]" >&2; exit 2 ;;
esac
[[ "$mhz" =~ ^[0-9]+([.][0-9]+)?$ ]] || exit 2
if [[ "$bench" != all ]]; then
    [[ "$action" == perf ]] || exit 2
    tests=("${@:3}")
    for name in "${tests[@]}"; do
        [[ "$name" =~ ^[0-9a-zA-Z_]+$ ]] || exit 2
        grep -q "^$name," ref.csv || { echo "unknown benchmark $name" >&2; exit 2; }
    done
elif (( $# > 3 )); then
    exit 2
fi
command -v vivado >/dev/null
mkdir -p build
if [[ "$action" == crossbar ]]; then
    work="$root/build/vivado-crossbar"
    mkdir -p "$work"
else
    work=$(mktemp -d "$root/build/vivado-$action-$mhz-XXXXXX")
fi
echo "Vivado build: $work"
git -C chiplab rev-parse HEAD > "$work/chiplab.commit"
git -C chiplab archive HEAD chip/soc_demo/nscscc-team fpga/nscscc-team \
    IP/AXI_SRAM_BRIDGE IP/APB_DEV IP/AMBA software/examples/nscscc_{func,perf}/obj |
    tar -xf - -C "$work"
mkdir -p "$work/IP/myCPU"
if [[ "$action" == crossbar ]]; then
    # create_project.tcl scans this directory even for IP-only generation.
    echo 'module unused_ip_export; endmodule' > "$work/IP/myCPU/unused_ip_export.v"
else
    cp -R src/. "$work/IP/myCPU/"
fi
cfg="$work/chip/soc_demo/nscscc-team/soc_config.vh"
if [[ "$action" == func ]]; then
    sed -i -e 's|^// `define RUN_FUNC_TEST|`define RUN_FUNC_TEST|' \
           -e 's|^`define RUN_PERF_TEST|// `define RUN_PERF_TEST|' "$cfg"
    grep -q '^`define RUN_FUNC_TEST' "$cfg"
else
    grep -q '^`define RUN_PERF_TEST' "$cfg"
fi
if grep -q '^[[:space:]]*`define RUN_PERF_NO_DELAY' "$cfg"; then
    echo "RUN_PERF_NO_DELAY is forbidden" >&2; exit 1
fi
if [[ "$action" == perf ]]; then
    python3 script/perf_images.py stage
    for image in build/perf20/*/inst_data.bin; do
        name=$(basename "$(dirname "$image")")
        cp "$image" "$work/software/examples/nscscc_perf/obj/$name/inst_data.bin"
    done
fi
# Collect enough inputs to associate each report with the exact RTL and images.
cd "$work"
find IP/myCPU chip/soc_demo/nscscc-team/soc_config.vh fpga/nscscc-team/constraints \
    fpga/nscscc-team/run_vivado/create_project.tcl software/examples/nscscc_*/obj \
    -type f \( -name '*.sv' -o -name '*.v' -o -name '*.vh' -o -name '*.svh' -o \
               -name '*.xdc' -o -name '*.tcl' -o -name '*.bin' \) -print0 |
    sort -z | xargs -0 sha256sum > inputs.sha256
cd fpga/nscscc-team/run_vivado
vivado -mode batch -source "$root/script/vivado.tcl" -tclargs "$action" "$mhz" "$bench" \
    2>&1 | tee "$work/run.log"
if [[ "$action" == elab || "$action" == func || "$action" == perf ]]; then
    run_dir=$PWD
    cd project/loongson.sim/sim_1/behav/xsim
    ./compile.sh 2>&1 | tee -a "$work/run.log"
    ./elaborate.sh 2>&1 | tee -a "$work/run.log"
    xsim=xsim.dir/tb_top_behav/axsim
    [[ -x "$xsim" ]]
    vivado_dir=$(dirname "$(dirname "$(readlink -f "$(command -v vivado)")")")
    run_image() {
        local name=$1 bin=$2
        echo "Running $name with the official XSim testbench"
        cp "$bin" "$run_dir/inst_data.bin"
        # The released testbench reads the whole 1 MiB SRAM and zero-fills
        # past EOF. Suppress only its repeated short-read diagnostic.
        LD_LIBRARY_PATH="$vivado_dir/lib/lnx64.o${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
            timeout "${XSIM_TIMEOUT:-2h}" "$xsim" 2>&1 |
            sed -u '/^WARNING: Insufficient data from the input file for \$fread$/d' |
            tee "$work/$name.log" | tee -a "$work/run.log"
        if grep -Eiq 'assertion violation|error:|fatal:|ERRO[RE]!!!|Fail!!!Total' "$work/$name.log"; then
            echo "Simulation error in $work/$name.log" >&2
            exit 1
        fi
        grep -q -- '----PASS!!!' "$work/$name.log"
    }
    if [[ "$action" == func ]]; then
        run_image func "$work/software/examples/nscscc_func/obj/main.bin"
    elif [[ "$action" == perf ]]; then
        if [[ "$bench" == all ]]; then
            mapfile -t tests < <(awk -F/ '/^file copy -force/ {print $(NF-2)}' "$run_dir/run_allbench.tcl")
            [[ ${#tests[@]} == 20 ]]
        fi
        for name in "${tests[@]}"; do
            run_image "$name" "$work/software/examples/nscscc_perf/obj/$name/inst_data.bin"
        done
    fi
fi
cd "$work"
sha256sum --quiet -c inputs.sha256
case "$action" in
    func)
        [[ $(grep -c 'Functional Test Point PASS!!!' run.log) == 58 ]]
        grep -q "Number 8'd58 Functional Test Point PASS!!!" run.log
        grep -q -- '----PASS!!!' run.log ;;
    perf)
        for name in "${tests[@]}"; do
            label=${name//_/ }
            case "$name" in
                stringsearch) label='string search' ;;
                my_memcmp)    label='memcmp' ;;
            esac
            grep -Fq "$label PASS!" "$name.log"
            grep -Fq "$label: Total Count(CPU count)" "$name.log"
        done
        [[ $(grep -c -- '----PASS!!!' run.log) == "${#tests[@]}" ]]
        ! grep -qE 'ERRO[RE]!!!|Fail!!!Total' run.log || exit 1 ;;
esac
echo "Completed $action in $work"
