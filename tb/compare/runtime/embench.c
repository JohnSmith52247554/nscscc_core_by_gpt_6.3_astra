#include "support.h"

void prepare(void)
{
    initialise_benchmark();
    warm_caches(1);
}

int run_bench(void)
{
    return benchmark();
}

int verify(int result)
{
    /* Embench returns -1 when a benchmark did not verify its output. */
    return verify_benchmark(result) == 1;
}
