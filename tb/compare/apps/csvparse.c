// Four-column CSV with embedded newlines, delimiters and doubled quotes.
#include "input.h"

static const char rows[] = "7,\"a,b\",0,z\n"
                           "1,\"say \"\"hi\"\"\",,stop\n"
                           "x,y,\"line\nbreak\",9\n"
                           "\",\",u,v,\"\"\n";
enum { ROW_BYTES = sizeof(rows)-1, N = 96*ROW_BYTES };
static char input[N], decoded[N];
static int used;

void prepare(void)
{
    for (int i = 0; i < N; ++i)
        input[i] = rows[i % ROW_BYTES];
}

int run_bench(void)
{
    enum { START, PLAIN, QUOTED, END_QUOTE } state = START;
    int fields = 0, records = 0, out = 0;
    for (int i = 0; i < N; ++i) {
        char c = input[i];
        if (state == QUOTED) {
            if (c == '"')
                state = END_QUOTE;
            else
                decoded[out++] = c;
        } else if (c == ',' || c == '\n') {
            decoded[out++] = 0;
            ++fields;
            if (c == '\n') {
                if (fields != 4)
                    return -1;
                ++records;
                fields = 0;
            }
            state = START;
        } else if (c == '"') {
            if (state == PLAIN)
                return -1;
            if (state == END_QUOTE)
                decoded[out++] = c;
            state = QUOTED;
        } else {
            if (state == END_QUOTE)
                return -1;
            decoded[out++] = c;
            state = PLAIN;
        }
    }
    used = out;
    return state == START && !fields ? records : -1;
}

int verify(int result)
{
    if (result != 384 || used > N)
        return 0;
    uint32_t h = INITIAL;
    for (int i = 0; i < used; ++i)
        h = accumulate(h, decoded[i]);
    return h == 0xd641d925u;
}
