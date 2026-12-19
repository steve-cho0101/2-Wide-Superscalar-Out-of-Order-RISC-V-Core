// sum.c - loops, loads and stores, multiply and divide.
// Returns 0 (pass) when every check holds.

#define N 32

static int data[N];

int main(void) {
    int sum = 0;
    for (int i = 0; i < N; i++) {
        data[i] = i * i;
    }
    for (int i = 0; i < N; i++) {
        sum += data[i];
    }
    // sum of squares 0..31 = 31*32*63/6 = 10416
    if (sum != 10416) return 1;
    if (sum / 7 != 1488) return 2;
    if (sum % 7 != 0) return 3;
    return 0;
}
