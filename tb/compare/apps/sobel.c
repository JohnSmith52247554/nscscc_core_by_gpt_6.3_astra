// L1 magnitude of the horizontal and vertical 3x3 Sobel gradients.
#include "input.h"

enum { WIDTH = 64, N = WIDTH*WIDTH, OUT = (WIDTH-2)*(WIDTH-2) };
static uint8_t frame[N];
static uint16_t magnitude[OUT];

void prepare(void)
{
    uint32_t seed = 1;
    for (int i = 0; i < N; ++i)
        frame[i] = sample(&seed);
}

int run_bench(void)
{
    int out = 0;
    for (int y = 1; y < WIDTH-1; ++y) {
        for (int x = 1; x < WIDTH-1; ++x) {
            const uint8_t *p = frame + y*WIDTH + x;
            int nw = p[-WIDTH-1], ne = p[-WIDTH+1];
            int sw = p[WIDTH-1], se = p[WIDTH+1];
            int gx = ne + 2*p[1] + se - nw - 2*p[-1] - sw;
            int gy = sw + 2*p[WIDTH] + se - nw - 2*p[-WIDTH] - ne;
            magnitude[out++] = (gx < 0 ? -gx : gx) + (gy < 0 ? -gy : gy);
        }
    }
    return out;
}

int verify(int result)
{
    uint32_t h = INITIAL;
    for (int i = 0; i < OUT; ++i)
        h = accumulate(h, magnitude[i]);
    return result == OUT && h == 0x82bb5e8fu;
}
