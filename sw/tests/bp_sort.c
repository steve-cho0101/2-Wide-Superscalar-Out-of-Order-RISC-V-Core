// bp_sort.c - branch-prediction benchmark: data-dependent branches, and calls.
//
//   insertion sort of pseudo-random values: how far each element moves
//     depends on the data, so its inner-loop exit is hard for any predictor
//   binary search: each step goes left or right depending on the key
//   recursive fib: deep calls and returns (the return address stack)
//
// Checks its own results; returns 0 if they are right.

#define N 64

static int v[N];
volatile int sink;

static unsigned seed = 12345;
static unsigned rnd(void) {
    seed = seed * 1103515245u + 12345u;
    return seed >> 16;
}

static void __attribute__((noinline)) sort(int *a, int n) {
    for (int i = 1; i < n; i++) {
        int x = a[i];
        int j = i - 1;
        while (j >= 0 && a[j] > x) {
            a[j + 1] = a[j];
            j--;
        }
        a[j + 1] = x;
    }
}

static int __attribute__((noinline)) find(const int *a, int n, int key) {
    int lo = 0, hi = n - 1;
    while (lo <= hi) {
        int mid = (lo + hi) >> 1;
        if (a[mid] == key) return mid;
        if (a[mid] < key) lo = mid + 1;
        else              hi = mid - 1;
    }
    return -1;
}

static int __attribute__((noinline)) fib(int n) {
    return n < 2 ? n : fib(n - 1) + fib(n - 2);
}

int main(void) {
    for (int i = 0; i < N; i++) v[i] = (int)(rnd() & 0x3ff);
    sort(v, N);
    for (int i = 1; i < N; i++)
        if (v[i - 1] > v[i]) return 1;

    int found = 0;
    for (int i = 0; i < N; i += 2)
        if (find(v, N, v[i]) >= 0) found++;
    if (found != N / 2) return 2;

    if (fib(12) != 144) return 3;
    sink = found;
    return 0;
}
