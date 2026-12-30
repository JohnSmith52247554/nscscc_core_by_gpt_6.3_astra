// Dijkstra shortest paths from vertex 0 on a connected weighted digraph.
#include "input.h"

enum { N = 256, DEGREE = 4 };
struct arc { uint16_t dest, cost; };
struct item { unsigned vertex, cost; };

static struct arc graph[N][DEGREE];
static unsigned distance[N];
// Each successful relaxation pushes once. Stale entries are skipped on pop.
static struct item heap[N*DEGREE + 2];
static unsigned count;

void prepare(void)
{
    uint32_t seed = 1;
    for (int i = 0; i < N; ++i) {
        graph[i][0].dest = (i+1)%N;
        graph[i][0].cost = 1 + sample(&seed);
        for (int j = 1; j < DEGREE; ++j) {
            graph[i][j].dest = sample(&seed);
            graph[i][j].cost = 1 + sample(&seed);
        }
    }
}

static void push(unsigned v, unsigned cost)
{
    unsigned i = ++count;
    while (i > 1 && heap[i/2].cost > cost) {
        heap[i] = heap[i/2];
        i /= 2;
    }
    heap[i] = (struct item){v, cost};
}

static struct item pop(void)
{
    struct item best = heap[1], last = heap[count--];
    unsigned i = 1;
    while (2*i <= count) {
        unsigned child = 2*i;
        if (child < count && heap[child+1].cost < heap[child].cost)
            ++child;
        if (last.cost <= heap[child].cost)
            break;
        heap[i] = heap[child];
        i = child;
    }
    heap[i] = last;
    return best;
}

int run_bench(void)
{
    int visits = 0;
    for (int i = 1; i < N; ++i)
        distance[i] = UINT32_MAX;
    distance[0] = 0;
    count = 0;
    push(0, 0);
    while (count) {
        struct item next = pop();
        if (next.cost != distance[next.vertex])
            continue;
        ++visits;
        for (int j = 0; j < DEGREE; ++j) {
            struct arc edge = graph[next.vertex][j];
            unsigned candidate = next.cost + edge.cost;
            if (candidate < distance[edge.dest]) {
                distance[edge.dest] = candidate;
                push(edge.dest, candidate);
            }
        }
    }
    return visits;
}

int verify(int result)
{
    // Expected distances computed independently by Bellman-Ford.
    uint32_t h = INITIAL;
    for (int i = 0; i < N; ++i)
        h = accumulate(h, distance[i]);
    return result == N && h == 0x75c6e959u;
}
