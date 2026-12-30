// ChipLab Linux simulation model. The unmodified LA32R kernel runs entirely
// on the DUT. The host supplies 128 MiB RAM, boot storage and a UART.
#include "Vlinux_tb.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <stdexcept>
#include <string>

namespace {
using u32 = uint32_t;
using u8 = uint8_t;
using cycles_t = unsigned long long;
cycles_t cycles;
constexpr u32 BOOT = 0x1c000000, UART = 0x1fe001e0;
u8 ram[1 << 27], boot[1 << 24];

u8 *location(u32 address) {
    // Same RAM aliases as ChipLab's run_prog in C/Linux mode.
    return (address >> 24) == (BOOT >> 24) ? boot + (address - BOOT)
                                           : ram + (address & (sizeof ram - 1));
}

void load_image(const char *path) {
    FILE *file = fopen(path, "r");
    if (!file) throw std::runtime_error("cannot open rom.vlog");
    u32 address = 0, regions = 0;
    char line[64];
    while (fgets(line, sizeof line, file)) {
        if (*line == '@') {
            address = strtoul(line + 1, nullptr, 16);
            ++regions;
        } else {
            char *end;
            unsigned long byte = strtoul(line, &end, 16);
            if (end == line || byte > 255 || !regions)
                throw std::runtime_error("malformed rom.vlog");
            *location(address++) = u8(byte);
        }
    }
    if (ferror(file) || regions != 3) throw std::runtime_error("incomplete rom.vlog");
    fclose(file);
}

// Register-level 16550 model. Writes to TX finish immediately. RX is paced,
// including the interrupt used by the Linux console on hardware line 1.
struct Console {
    u8 ier = 0, lcr = 0, mcr = 0, scratch = 0, dll = 1, dlm = 0, fifo = 0;
    bool tx_irq = false, enter_sent = false, command_sent = false;
    bool saw_linux = false, saw_init = false, saw_uname = false, passed = false;
    std::string line, input;
    cycles_t rx_after = 0;

    bool has_rx() const { return !input.empty() && cycles >= rx_after; }
    u8 cause() const {
        if ((ier & 1) && has_rx()) return 4;
        if ((ier & 2) && tx_irq) return 2;
        return 1;
    }
    void send(const std::string &s) {
        input += s;
        rx_after = cycles + 3000;
    }
    void print(char c) {
        putchar(c);
        fflush(stdout);
        if (c == '\r') return;
        if (c == '\n') {
            if (line.find("Linux version ") != std::string::npos) saw_linux = true;
            if (line.find("Run /init as init process") != std::string::npos) saw_init = true;
            if (line.find("Kernel panic") != std::string::npos ||
                line.find("Oops:") != std::string::npos)
                throw std::runtime_error("kernel error");
            if (command_sent && line.rfind("Linux ", 0) == 0 &&
                line.find("loongarch32 GNU/Linux") != std::string::npos)
                saw_uname = true;
            if (saw_uname && line == "LA32R_LINUX_OK") passed = true;
            line.clear();
            return;
        }
        line += c;
        if (saw_init && !enter_sent && line.find("activate this console") != std::string::npos) {
            send("\r");
            enter_sent = true;
        }
        if (saw_linux && saw_init && !command_sent && line.find("# ") != std::string::npos) {
            // Quoting keeps the echoed command distinct from its actual result.
            send("uname -a && echo LA32R'_LINUX_OK'\r");
            command_sent = true;
        }
    }
    void write(unsigned offset, u8 data) {
        if ((lcr & 128) && offset == 0) { dll = data; return; }
        if ((lcr & 128) && offset == 1) { dlm = data; return; }
        switch (offset) {
            case 0: print(char(data)); tx_irq = true; break;
            case 1: if (!(ier & 2) && (data & 2)) tx_irq = true;
                    ier = data & 15; break;
            case 2: fifo = (data & 1) ? 0xc0 : 0; break;
            case 3: lcr = data; break;
            case 4: mcr = data; break;
            case 7: scratch = data; break;
        }
    }
    u8 read(unsigned offset) {
        if ((lcr & 128) && offset == 0) return dll;
        if ((lcr & 128) && offset == 1) return dlm;
        switch (offset) {
            case 0: if (has_rx()) {
                        u8 c = u8(input.front());
                        input.erase(0, 1);
                        rx_after = cycles + 3000;
                        return c;
                    }
                    return 0;
            case 1: return ier;
            case 2: {
                u8 id = cause();
                if (id == 2) tx_irq = false;
                return fifo | id;
            }
            case 3: return lcr;
            case 4: return mcr;
            case 5: return 0x60 | has_rx();
            case 6: return (mcr & 16) ? ((mcr & 2) << 3) | ((mcr & 1) << 5)
                                    | ((mcr & 12) << 4) : 0xb0;
            case 7: return scratch;
        }
        return 0;
    }
} uart;

u32 read_word(u32 address) {
    if ((address & ~7u) == UART)
        return u32(uart.read(address & 7)) << (8 * (address & 3));
    u32 word;
    memcpy(&word, location(address & ~3u), sizeof word);
    return word;
}

void write_word(u32 address, u32 data, u8 strobe) {
    u32 base = address & ~3u;
    for (unsigned i = 0; i < 4; ++i) {
        if (!(strobe & (1 << i))) continue;
        u8 byte = u8(data >> (i * 8));
        if ((base & ~7u) == UART) uart.write(base + i - UART, byte);
        else *location(base + i) = byte;
    }
}

struct Burst {
    u32 address, id, remaining, step;
    Burst(u32 a, u32 i, u32 len, u32 size, u32 type):
        address(a), id(i), remaining(len + 1), step(1u << size) {
        if (type != 1 || size > 2 || len > 15 || (a & 4095) + remaining * step > 4096)
            throw std::runtime_error("invalid AXI burst");
    }
    bool next() { address += step; return --remaining == 0; }
};

struct Bus {
    std::deque<Burst> reads, writes;
    bool read_pending = false, reply_pending = false;
    u32 read_data = 0, reply_id = 0;

    void drive(Vlinux_tb &d) {
        d.intrpt = uart.cause() != 1 ? 2 : 0;
        d.arready = reads.size() < 4;
        d.awready = writes.size() < 4;
        d.wready = !writes.empty() && !reply_pending;
        if (!read_pending && !reads.empty()) {
            read_data = read_word(reads.front().address);
            read_pending = true;
        }
        d.rvalid = read_pending;
        d.rdata = read_data;
        d.rid = read_pending ? reads.front().id : 0;
        d.rlast = read_pending && reads.front().remaining == 1;
        d.bvalid = reply_pending;
        d.bid = reply_id;
    }

    void accept(const Vlinux_tb &d) {
        if (d.rvalid && d.rready) {
            if (reads.front().next()) reads.pop_front();
            read_pending = false;
        }
        if (d.bvalid && d.bready) reply_pending = false;
        if (d.wvalid && d.wready) {
            Burst &w = writes.front();
            if (d.wid != w.id || bool(d.wlast) != (w.remaining == 1))
                throw std::runtime_error("invalid AXI write ID or WLAST");
            write_word(w.address, d.wdata, d.wstrb);
            if (w.next()) {
                reply_pending = true;
                reply_id = w.id;
                writes.pop_front();
            }
        }
        if (d.awvalid && d.awready)
            writes.emplace_back(d.awaddr, d.awid, d.awlen, d.awsize, d.awburst);
        if (d.arvalid && d.arready)
            reads.emplace_back(d.araddr, d.arid, d.arlen, d.arsize, d.arburst);
    }
};

struct Monitor {
    cycles_t retired = 0, userspace = 0, interrupts = 0, refills = 0, last_progress = 0;
    u32 pc = 0;
    std::array<unsigned,64> trap_count{};
    cycles_t debug_start = ~cycles_t(0);
    Monitor() {
        if (const char *p = getenv("LINUX_TRACE_START")) debug_start = strtoull(p, nullptr, 0);
    }
    void observe(const Vlinux_tb &d) {
        if (d.retire0 || d.retire1) {
            last_progress = cycles;
            retired += d.retire0 + d.retire1 + d.loop_extra + d.retire2;
            if (d.user_mode) userspace += d.retire0 + d.retire1 + d.loop_extra + d.retire2;
            pc = d.loop_extra ? d.loop_last_pc : d.retire2 ? d.pc2 : d.retire1 ? d.pc1 : d.pc0;
        }
        if (d.exception) {
            ++trap_count[d.cause];
            interrupts += d.cause == 0;
            refills += d.cause == 63;
            if (trap_count[d.cause] <= 4 || cycles >= debug_start)
                fprintf(stderr,"cycle=%llu trap=%u epc=%08x badv=%08x\n",
                        cycles, d.cause, d.epc, d.badv);
        }
        if (cycles >= debug_start && d.retire0)
            fprintf(stderr,"%llu %08x %08x %u %08x %08x\n",
                    cycles, d.pc0, d.ins0, d.retire1, d.pc1, d.ins1);
        if (cycles - last_progress > 50000000)
            throw std::runtime_error("retirement timeout");
    }
    void report() const {
        fprintf(stderr, "cycle=%llu pc=%08x retired=%llu userspace=%llu irq=%llu tlbr=%llu syscall=%u\n",
                cycles, pc, retired, userspace, interrupts, refills, trap_count[11]);
    }
};
} // namespace

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    Verilated::commandArgs(argc, argv);
    Vlinux_tb dut;
    Monitor monitor;
    Bus bus;
    try {
        load_image(argv[1]);
        const cycles_t limit = strtoull(argv[2], nullptr, 0);
        for (cycles = 0; cycles < limit && !Verilated::gotFinish(); ++cycles) {
            dut.aresetn = cycles >= 16;
            dut.aclk = 0;
            bus.drive(dut);
            dut.eval();
            if (dut.aresetn) {
                monitor.observe(dut);
                bus.accept(dut);
            }
            dut.aclk = 1;
            dut.eval();
            if ((cycles & 0xffffff) == 0) monitor.report();
            if (uart.passed) break;
        }
        if (!uart.passed || !monitor.userspace || !monitor.refills ||
            !monitor.interrupts || !monitor.trap_count[11])
            throw std::runtime_error("no verified Linux shell execution");
    } catch (const std::exception &e) {
        monitor.report();
        fprintf(stderr, "LINUX FAILED: %s\n",e.what());
        return 1;
    }
    dut.final();
    monitor.report();
    fprintf(stderr,"LINUX PASS\n");
    return 0;
}
