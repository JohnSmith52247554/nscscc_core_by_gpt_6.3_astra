#include "machine.h"

extern unsigned long get_count(void);
extern void prepare(void);
extern int run_bench(void);
extern int verify(int result);

void shell1(void)
{
    prepare();
    unsigned long start = get_count();
    int result = run_bench();
    unsigned long elapsed = get_count() - start;
    int ok = verify(result);
    *(volatile unsigned *)CONFREG_CR1 = elapsed;
    *(volatile unsigned *)CONFREG_CR2 = ok == 1 ? 0x600d600dU : 0xbad00001U;
    /* A readback makes the last posted write visible before test_finish. */
    (void)*(volatile unsigned *)CONFREG_CR2;
}
