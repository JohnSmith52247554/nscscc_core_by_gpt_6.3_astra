// Both loops execute 32,768 XOR/add pairs. Only the source dependencies change.
void prepare(void) {}

int run_bench(void)
{
    unsigned a = 1, b = 2, c = 3, d = 4;
    for (unsigned i = 0; i < 8192; ++i) {
        a = ((INDEPENDENT ? a : d) ^ 0x257u) + 71;
        b = ((INDEPENDENT ? b : a) ^ 0x257u) + 71;
        c = ((INDEPENDENT ? c : b) ^ 0x257u) + 71;
        d = ((INDEPENDENT ? d : c) ^ 0x257u) + 71;
    }
    return a + b + c + d;
}

int verify(int result)
{
    return result == (INDEPENDENT ? 2359306 : 9436124);
}
