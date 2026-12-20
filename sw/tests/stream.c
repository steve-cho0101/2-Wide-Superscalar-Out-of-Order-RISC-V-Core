// stream.c - walks an array twice the size of the default D-cache.
// Most loads miss, and the misses do not depend on each other, so a cache
// with several MSHRs can have several line reads in flight at once.
// Returns 0 (pass) when every check holds.

#define N 2048                       // 8 KiB of words

static int a[N];

int main(void) {
    // volatile: keep the compiler from folding the sums into constants
    volatile int *p = a;

    for (int i = 0; i < N; i++)      // write misses: write-allocate
        p[i] = i;

    int sum = 0;
    for (int i = 0; i < N; i++)      // read misses: one per line, then 3 hits
        sum += p[i];
    if (sum != (N - 1) * N / 2) return 1;

    int sum4 = 0;
    for (int i = 0; i < N; i += 4)   // one word per 16-byte line: every load misses
        sum4 += p[i];
    if (sum4 != 4 * ((N / 4 - 1) * (N / 4) / 2)) return 2;

    return 0;
}
