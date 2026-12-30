// Reuse a stock comparison model. Change only the software-visible
// SIMU_FLAG after reset so that the original image selects its FPGA loop.
#include "Vnscscc_tb.h"
#include "Vnscscc_tb___024root.h"
#include <cstdio>

int main(int argc, char **argv) {
    VerilatedContext ctx;
    ctx.threads(1);
    ctx.commandArgs(argc, argv);
    Vnscscc_tb top(&ctx);
    auto &root = *top.rootp;
    auto &flag = root.nscscc_tb__DOT__dut__DOT__u_confreg__DOT__simu_flag;
    bool changed = false;
    top.eval();
    while (!ctx.gotFinish() && top.eventsPending()) {
        ctx.time(top.nextTimeSlot());
        top.eval();
        if (!changed && root.nscscc_tb__DOT__cycles == 1) {
            if (flag != 0xffffffffu) return 2;
            flag = 0;
            changed = true;
            std::puts("Workload experiment: SIMU_FLAG=0, default SRAM and clocks");
        }
    }
    top.final();
    return !ctx.gotFinish() || ctx.gotError() || !changed || flag != 0;
}
