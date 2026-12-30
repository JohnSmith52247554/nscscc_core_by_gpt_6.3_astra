// Optional Linux driver for the combined NSCSCC image. Reuses the unmodified
// Verilator model from sim.py build perf. Fork only between complete evals.
#include "Vnscscc_tb.h"
#include "Vnscscc_tb___024root.h"
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <csignal>
#include <string>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

static bool next_event(Vnscscc_tb& top, VerilatedContext& ctx) {
    if (ctx.gotFinish() || !top.eventsPending()) return false;
    ctx.time(top.nextTimeSlot());
    top.eval();
    return true;
}

static int run_case(Vnscscc_tb& top, VerilatedContext& ctx, pid_t owner,
                    const char* name, unsigned switches) {
    // A cancelled launcher must not leave background simulations running.
    if (prctl(PR_SET_PDEATHSIG, SIGTERM) != 0 || getppid() != owner) return 1;
    if (!std::freopen((std::string(name) + ".log").c_str(), "w", stdout)
        || dup2(STDOUT_FILENO, STDERR_FILENO) < 0) return 1;
    top.atClone();
    // This is the testbench's external switch input. All architectural and
    // microarchitectural state, including clocks and in-flight AXI, is inherited.
    top.rootp->nscscc_tb__DOT__switches = switches;
    while (next_event(top, ctx)) {}
    top.final();
    return !ctx.gotFinish() || ctx.gotError();
}

int main(int argc, char** argv) {
    // argv: Python, verification script, job count, case count, name/switch pairs, plusargs.
    if (argc < 7) return 2;
    const int jobs = std::atoi(argv[3]);
    const int count = std::atoi(argv[4]);
    if (jobs < 1 || jobs > 2 || count < 1 || count > 20 || argc < 5 + count*2) return 2;
    VerilatedContext ctx;
    ctx.threads(1);
    ctx.commandArgs(argc, argv);
    Vnscscc_tb top(&ctx);
    top.eval();
    // The launcher checks the counter setup and switch-read opcodes in the
    // original image. Accept either slot of the final DMW setup sequence.
    for (;;) {
        if (!next_event(top, ctx)) {
            std::fprintf(stderr, "No allbench checkpoint reached\n");
            return 1;
        }
        const auto pc = top.rootp->nscscc_tb__DOT__last_pc;
        if (pc >= 0x1c0001b8 && pc <= 0x1c0001c8) break;
    }
    std::printf("allbench checkpoint after %llu cycles, last PC %08x\n",
                static_cast<unsigned long long>(top.rootp->nscscc_tb__DOT__cycles),
                top.rootp->nscscc_tb__DOT__last_pc);
    top.prepareClone();
    const pid_t owner = getpid();
    int active = 0, started = 0, errors = 0;
    while (started < count || active) {
        if (started < count && active < jobs) {
            const char* name = argv[5 + started*2];
            const unsigned switches = std::atoi(argv[6 + started*2]);
            std::printf("Running allbench/%s, switch 0x%02x\n", name, switches);
            std::fflush(nullptr);
            const pid_t pid = fork();
            if (pid == 0) return run_case(top, ctx, owner, name, switches);
            if (pid < 0) {
                std::perror("fork");
                ++errors;
                started = count;
            } else {
                ++started;
                ++active;
            }
        } else {
            int status;
            if (waitpid(-1, &status, 0) < 0) {
                if (errno == EINTR) continue;
                std::perror("waitpid");
                return 1;
            }
            if (!WIFEXITED(status) || WEXITSTATUS(status)) ++errors;
            --active;
        }
    }
    if (errors) {
        std::fprintf(stderr, "%d allbench jobs failed, inspect the case logs\n", errors);
        return 1;
    }
    // Replace this launcher with the log checker only after every child exited.
    execl(argv[1], argv[1], argv[2], "--verify", nullptr);
    std::perror("exec");
    return 1;
}
