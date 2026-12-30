// Read exactly 256 KiB. Smaller buffers wrap around more often.
enum { WORDS = KIB * 256 };
static volatile unsigned data[WORDS] __attribute__((aligned(64)));

void prepare(void)
{
    for (unsigned i = 0; i < WORDS; ++i)
        data[i] = (i & 1023) + 1;
}

int run_bench(void)
{
    unsigned a = 0, b = 0, c = 0, d = 0;
    for (unsigned pass = 0; pass < 256 / KIB; ++pass) {
        for (volatile unsigned *p = data; p < data + WORDS; p += 8) {
            a += p[0];
            b += p[1];
            c += p[2];
            d += p[3];
            a += p[4];
            b += p[5];
            c += p[6];
            d += p[7];
        }
    }
    return a + b + c + d;
}

int verify(int result)
{
    return result == 65536 / 2 * 1025;
}
