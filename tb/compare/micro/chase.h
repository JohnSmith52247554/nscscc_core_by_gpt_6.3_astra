// The linear congruential permutation visits every word once per orbit.
// Generate links outside the timed region, then walk real dependent pointers.
#ifndef MULTIPLIER
#define MULTIPLIER 1664525u
#define INCREMENT 1013904223u
#define FINAL_INDEX 40933
#endif

enum { WORDS = KIB * 256 };
struct node { struct node *next; };
static struct node ring[WORDS] __attribute__((aligned(64)));

void prepare(void)
{
    for (unsigned i = 0; i < WORDS; ++i) {
        unsigned j = (MULTIPLIER * i + INCREMENT) & (WORDS - 1);
        ring[i].next = &ring[j];
    }
#ifdef READ_SWEEP
    // Read one pointer per 16 bytes before timing. This evicts dirty lines
    // from initialization and also changes the initial cache contents.
    for (unsigned i = 0; i < WORDS; i += 4)
        (void)((volatile struct node *)ring)[i].next;
#endif
}

int run_bench(void)
{
    struct node *p = ring;
    // Avoid a whole number of orbits so skipping the loop fails verification.
    for (unsigned i = 0; i < 4095; ++i)
        p = p->next;
    return p - ring;
}

int verify(int result)
{
    // Index after 4095 iterations modulo 65536, then reduced to this range.
    return result == (FINAL_INDEX & (WORDS - 1));
}
