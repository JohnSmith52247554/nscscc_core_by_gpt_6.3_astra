// Knuth-Morris-Pratt search, retaining overlapping matches.
#include "input.h"

enum { N = 8192, M = 7 };
static const char needle[] = "ACACACA";
static char text[N];
static uint16_t matches[N];

void prepare(void)
{
    uint32_t seed = 1;
    for (int i = 0; i < N; ++i)
        text[i] = sample(&seed) < 128 ? 'A' : 'C';
}

int run_bench(void)
{
    int prefix[M] = {0};
    int j = 0, count = 0;
    for (int i = 1; i < M; ++i) {
        while (j && needle[i] != needle[j])
            j = prefix[j-1];
        if (needle[i] == needle[j])
            ++j;
        prefix[i] = j;
    }
    j = 0;
    for (int i = 0; i < N; ++i) {
        while (j && text[i] != needle[j])
            j = prefix[j-1];
        if (text[i] == needle[j])
            ++j;
        if (j == M) {
            matches[count++] = i+1-M;
            j = prefix[M-1];
        }
    }
    return count;
}

int verify(int result)
{
    if (result != 79)
        return 0;
    uint32_t h = INITIAL;
    for (int i = 0; i < result; ++i)
        h = accumulate(h, matches[i]);
    return h == 0xd47f2a70u;
}
