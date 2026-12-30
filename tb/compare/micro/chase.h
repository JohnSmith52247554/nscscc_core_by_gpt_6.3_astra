// The linear congruential permutation visits every word once per orbit.
// Generate links outside the timed region, then walk real dependent pointers.
enum { WORDS = KIB * 256 };
struct node { struct node *next; };
static struct node ring[WORDS] __attribute__((aligned(64)));

void prepare(void)
{
    for (unsigned i = 0; i < WORDS; ++i) {
        unsigned j = (1664525u * i + 1013904223u) & (WORDS - 1);
        ring[i].next = &ring[j];
    }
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
    return result == (40933 & (WORDS - 1));
}
