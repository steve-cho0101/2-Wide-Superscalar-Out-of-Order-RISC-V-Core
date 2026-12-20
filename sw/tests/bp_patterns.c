// bp_patterns.c - branch-prediction benchmark: branches whose direction
// follows a pattern set by the branches just before them.
//
// A 2-bit counter per branch learns only each branch's usual direction, so
// it misses every exit of a short loop and every "odd one out" of a pattern.
// A predictor that uses global history (TAGE) can learn them all.
// Checked by trace comparison; returns 0.

volatile int trip = 3;     // volatile: keep the compiler from unrolling the inner loop
volatile int sink;

static int __attribute__((noinline)) patterns(int n) {
    int a = 0, b = 0, c = 0;
    int m = trip;
    for (int i = 0; i < n; i++) {
        // Inner loop of 3: its exit branch goes the other way every third time
        for (int j = 0; j < m; j++) a += j ^ i;

        // Period 4: taken, taken, taken, not taken
        if ((i & 3) != 3) b += i;
        else              b -= a;

        // Alternating
        if (i & 1) c ^= a;
        else       c += b;

        // Correlated: decided by the two branches above
        if ((i & 1) && ((i & 3) != 3)) a += 7;
        else                           a ^= c;
    }
    return a ^ b ^ c;
}

int main(void) {
    sink = patterns(600);
    return 0;
}
