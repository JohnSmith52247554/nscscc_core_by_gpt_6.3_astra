// Exactly 4096 taken and 4096 untaken decisions over the two passes.
static unsigned char flags[4096] __attribute__((aligned(64)));

void prepare(void)
{
    for (unsigned i = 0; i < sizeof flags; ++i)
        flags[i] = (i >> 6) & 1;
    if (SHUFFLE) {
        unsigned seed = 0x94256ac3u;
        for (unsigned i = sizeof flags - 1; i > 0; --i) {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            unsigned j = ((seed >> 16) * (i + 1)) >> 16;
            unsigned char tmp = flags[i];
            flags[i] = flags[j];
            flags[j] = tmp;
        }
    }
}

int __attribute__((aligned(64))) run_bench(void)
{
    unsigned sum = 0;
    for (unsigned pass = 0; pass < 2; ++pass)
        for (unsigned i = 0; i < sizeof flags; ++i)
            if (flags[i]) {
                // A conditional compiler barrier keeps a real branch.
                __asm__ volatile ("" : "+r"(sum));
                sum += i + 1;
            }
    return sum;
}

int verify(int result)
{
    return result == (SHUFFLE ? 8298930 : 8521728);
}
