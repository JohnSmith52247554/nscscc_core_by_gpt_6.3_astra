// 21-tap triangular low-pass filter. Keep the full, unscaled accumulator.
#include "input.h"

enum { N = 1024, TAPS = 21 };
static int16_t samples[N + TAPS - 1];
static const int16_t taps[TAPS] = {
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1
};
static int32_t output[N];

void prepare(void)
{
    uint32_t seed = 1;
    for (int i = 0; i < N + TAPS - 1; ++i)
        samples[i] = sample(&seed) - 128;
}

int run_bench(void)
{
    for (int i = 0; i < N; ++i) {
        int32_t sum = 0;
        for (int j = 0; j < TAPS; ++j)
            sum += samples[i+j] * taps[j];
        output[i] = sum;
    }
    return N;
}

int verify(int result)
{
    // The reference applies an 11-sample moving sum twice.
    uint32_t h = INITIAL;
    for (int i = 0; i < N; ++i)
        h = accumulate(h, output[i]);
    return result == N && h == 0x001aaf5cu;
}
