// Supplementary ChipLab lab tests. The RAM has a sparse 32-bit physical
// address space so the different high mappings in n72 remain distinct.
#include "Vcore_top.h"
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <stdexcept>
#include <unordered_map>

namespace {
using u32 = uint32_t;
std::unordered_map<u32,u32> ram;
constexpr u32 boot = 0x1c000000, score = 0xbfd0f050;
unsigned points = 0;
bool initialized = false;

void load(const char *path) {
    std::ifstream in(path, std::ios::binary);
    u32 address = boot;
    char c;
    while (in.get(c)) {
        ram[address >> 2] |= u32(uint8_t(c)) << (8 * (address & 3));
        ++address;
    }
    if (!in.eof() || address == boot) throw std::runtime_error("bad test image");
}

void write(u32 address, u32 data, unsigned strobe) {
    u32 &word = ram[address >> 2];
    for (int i = 0; i < 4; ++i) {
        if (strobe & (1u << i)) {
            u32 mask = 255u << (8 * i);
            word = (word & ~mask) | (data & mask);
        }
    }
    if (address != score) return;
    if (!initialized && word == 0) {
        initialized = true;
        return;
    }
    ++points;
    if (!initialized || points > 81 || strobe != 15 || word != ((points << 24) | points)) {
        std::fprintf(stderr, "Test %u reported %08x\n", points, word);
        throw std::runtime_error("score mismatch");
    }
    std::printf("Test %u PASS\n", points);
}

struct Burst {
    u32 address = 0, id = 0, step = 0, left = 0;
    void start(u32 a, u32 tag, u32 len, u32 size, u32 burst) {
        if (burst != 1 || size > 2 || len > 15)
            throw std::runtime_error("invalid burst");
        address = a;
        id = tag;
        step = 1u << size;
        left = len+1;
    }
    void advance() { address += step; --left; }
};
} // namespace

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    Verilated::commandArgs(argc, argv);
    Vcore_top d;
    Burst rd, wr;
    bool reply = false;
    d.intrpt = d.break_point = d.infor_flag = d.reg_num = 0;
    d.rresp = d.bresp = 0;
    try {
        load(argv[1]);
        for (unsigned t = 0; t < 2000000 && !Verilated::gotFinish(); ++t) {
            d.aresetn = t >= 16;
            d.aclk = 0;
            d.arready = !rd.left;
            d.rvalid = rd.left != 0;
            d.rlast = rd.left == 1;
            d.rid = rd.id;
            d.rdata = d.rvalid ? ram[rd.address >> 2] : 0;
            d.awready = !wr.left && !reply;
            d.wready = wr.left != 0;
            d.bid = wr.id;
            d.bvalid = reply;
            d.eval();
            if (d.aresetn) {
                if (d.rvalid && d.rready) rd.advance();
                if (d.bvalid && d.bready) reply = false;
                if (d.wvalid && d.wready) {
                    if (wr.id != d.wid || bool(d.wlast) != (wr.left == 1))
                        throw std::runtime_error("write ID or WLAST mismatch");
                    write(wr.address, d.wdata, d.wstrb);
                    wr.advance();
                    reply = !wr.left;
                }
                if (d.arready && d.arvalid) rd.start(d.araddr, d.arid, d.arlen, d.arsize, d.arburst);
                if (d.awready && d.awvalid) wr.start(d.awaddr, d.awid, d.awlen, d.awsize, d.awburst);
                if (d.ws_valid && d.debug0_wb_pc == boot + 0x200) {
                    if (points != 81) throw std::runtime_error("incomplete tests");
                    d.final();
                    std::printf("EXTFUNC PASS 81/81 cycles=%u\n", t);
                    return 0;
                }
            }
            d.aclk = 1;
            d.eval();
        }
        throw std::runtime_error("missing test_finish");
    } catch (const std::exception &e) {
        std::fprintf(stderr, "EXTFUNC FAILED at test %u: %s\n", points, e.what());
        return 1;
    }
}
