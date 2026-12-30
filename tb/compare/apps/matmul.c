// Dense signed 24x24 matrix product in row-major order.
#include "input.h"

enum { N = 24 };
static int16_t a[N][N], b[N][N];
static int32_t c[N][N];

void prepare(void)
{
    uint32_t seed = 1;
    for (int i = 0; i < N; ++i)
        for (int j = 0; j < N; ++j)
            a[i][j] = sample(&seed) - 128;
    for (int i = 0; i < N; ++i)
        for (int j = 0; j < N; ++j)
            b[i][j] = sample(&seed) - 128;
}

int run_bench(void)
{
    for (int i = 0; i < N; ++i) {
        for (int j = 0; j < N; ++j) {
            int32_t sum = 0;
            for (int k = 0; k < N; ++k)
                sum += a[i][k] * b[k][j];
            c[i][j] = sum;
        }
    }
    return N*N;
}

int verify(int result)
{
    uint32_t h = INITIAL;
    for (int i = 0; i < N; ++i)
        for (int j = 0; j < N; ++j)
            h = accumulate(h, c[i][j]);
    return result == N*N && h == 0xcc4a9a2du;
}
