#ifndef COMPARE_APPS_INPUT_H
#define COMPARE_APPS_INPUT_H

#include <stdint.h>

// Keep input generation and result checking outside the timed interval.
static inline uint8_t sample(uint32_t *seed)
{
    *seed = *seed * 1664525u + 1013904223u;
    return *seed >> 24;
}

// FNV-1a update per output element, independent of the host byte order.
#define INITIAL 2166136261u
static inline uint32_t accumulate(uint32_t state, uint32_t value)
{
    return (state ^ value) * 16777619u;
}

#endif
