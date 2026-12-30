// Eight scans through a 4 KiB string. Empty barriers pin the two instruction
// orders without adding an operation to the loop body.
static unsigned char bytes[4096] __attribute__((aligned(64)));

void prepare(void)
{
    for (unsigned i = 0; i < sizeof bytes - 1; ++i)
        bytes[i] = 1;
    bytes[sizeof bytes - 1] = 0;
}

int __attribute__((aligned(64))) run_bench(void)
{
    unsigned sum = 0;
    for (unsigned pass = 0; pass < 8; ++pass) {
        unsigned char *p = bytes;
        unsigned byte;
        do {
            if (LOAD_FIRST) {
                byte = *p;
                __asm__ volatile ("" : "+r"(p), "+r"(byte));
                ++p;
            } else {
                ++p;
                __asm__ volatile ("" : "+r"(p));
                byte = p[-1];
            }
        } while (byte);
        sum += p - bytes;
    }
    return sum;
}

int verify(int result)
{
    return result == 8 * sizeof bytes;
}
