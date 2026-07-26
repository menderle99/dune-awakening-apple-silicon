// Timing probe: is the unaligned-atomic path hardware-fast or trap-and-emulate-slow?
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>

#define N 200000

static double bench(void *p) {
    struct timespec a, b;
    clock_gettime(CLOCK_MONOTONIC, &a);
    for (int i = 0; i < N; i++) {
        uint64_t v = 1;
#if defined(__aarch64__)
        __asm__ __volatile__("ldaddal %[v], %[v], [%[a]]" : [v] "+r"(v) : [a] "r"(p) : "memory");
#else
        __asm__ __volatile__("lock xaddq %[v], (%[a])" : [v] "+r"(v) : [a] "r"(p) : "memory", "cc");
#endif
    }
    clock_gettime(CLOCK_MONOTONIC, &b);
    double ns = (b.tv_sec - a.tv_sec) * 1e9 + (b.tv_nsec - a.tv_nsec);
    return ns / N;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    void *raw;
    if (posix_memalign(&raw, 64, 256)) return 1;
    memset(raw, 0, 256);
#if defined(__aarch64__)
    printf("=== arm64 native (LDADDAL) ===\n");
#else
    printf("=== x86_64 under Rosetta 2 (LOCK XADDQ) ===\n");
#endif
    for (int off = 0; off <= 16; off += 1) {
        if (off != 0 && off != 4 && off != 8 && off != 9 && off != 12 && off != 15 && off != 16) continue;
        if (getenv("SAFE_ONLY") && ((off & 15) + 8) > 16) continue;
        char *p = (char *)raw + off;
        bench(p); // warm
        double t = bench(p);
        printf("offset %-3d (%s 16B granule): %8.2f ns/op\n", off,
               ((off & 15) + 8) > 16 ? "CROSSES" : "within ", t);
    }
    return 0;
}
