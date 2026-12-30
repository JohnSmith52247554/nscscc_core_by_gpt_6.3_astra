// Escape-time image, 48x32, with 12 bits after the binary point.
#include "input.h"

enum { WIDTH = 48, HEIGHT = 32, SCALE = 4096 };
static int32_t xgrid[WIDTH], ygrid[HEIGHT];
static uint8_t image[HEIGHT][WIDTH];

void prepare(void)
{
    for (int i = 0; i < WIDTH; ++i)
        xgrid[i] = -2*SCALE + i*256;
    for (int i = 0; i < HEIGHT; ++i)
        ygrid[i] = -SCALE + i*256;
}

static int floor_q12(int z)
{
    // Floor division for either sign. The escape test keeps |z| <= 4*SCALE^2.
    return z >= 0 ? z/SCALE : -1 - ((-1-z)/SCALE);
}

int run_bench(void)
{
    int total = 0;
    for (int y = 0; y < HEIGHT; ++y) {
        for (int x = 0; x < WIDTH; ++x) {
            int a = 0, b = 0, steps = 0;
            while (steps < 16 && a*a + b*b <= 4*SCALE*SCALE) {
                int real = floor_q12(a*a-b*b) + xgrid[x];
                b = floor_q12(2*a*b) + ygrid[y];
                a = real;
                ++steps;
            }
            image[y][x] = steps;
            total += steps;
        }
    }
    return total;
}

int verify(int result)
{
    uint32_t h = INITIAL;
    for (int y = 0; y < HEIGHT; ++y)
        for (int x = 0; x < WIDTH; ++x)
            h = accumulate(h, image[y][x]);
    return result == 12193 && h == 0xf73b9d92u;
}
