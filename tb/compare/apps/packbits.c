// PackBits run-length coding of 128 records with varying literal prefixes.
#include "input.h"

enum { N = 4096 };
static uint8_t source[N], coded[2*N], restored[N];

void prepare(void)
{
    uint32_t seed = 1;
    for (int i = 0; i < N; ++i) {
        uint8_t byte = sample(&seed);
        source[i] = i%32 < (i/32)%25+1 ? byte : i/32;
    }
}

static int starts_run(int p)
{
    return p+2 < N && source[p] == source[p+1] && source[p] == source[p+2];
}

int run_bench(void)
{
    int n = 0;
    for (int i = 0; i < N; ) {
        int start = i;
        if (starts_run(i)) {
            i += 3;
            while (i < N && i-start < 128 && source[i] == source[start])
                ++i;
            coded[n++] = 257 - (i-start);
            coded[n++] = source[start];
        } else {
            do { ++i; } while (i < N && i-start < 128 && !starts_run(i));
            coded[n++] = i-start-1;
            for (int j = start; j < i; ++j)
                coded[n++] = source[j];
        }
    }

    int out = 0;
    for (int i = 0; i < n; ) {
        int header = coded[i++];
        int length = header < 128 ? header+1 : 257-header;
        if (out+length > N)
            return -1;
        if (header < 128) {
            if (i+length > n)
                return -1;
            while (length--)
                restored[out++] = coded[i++];
        } else {
            if (header == 128 || i == n)
                return -1;
            uint8_t byte = coded[i++];
            while (length--)
                restored[out++] = byte;
        }
    }
    return out == N ? n : -1;
}

int verify(int result)
{
    if (result != 2012)
        return 0;
    uint32_t h = INITIAL;
    for (int i = 0; i < result; ++i)
        h = accumulate(h, coded[i]);
    for (int i = 0; i < N; ++i)
        if (source[i] != restored[i])
            return 0;
    return h == 0x69c4844du;
}
