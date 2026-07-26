// Test: do unaligned atomic RMW ops fault on this machine?
// arm64  : LDADDAL (LSE atomic add)
// x86_64 : LOCK XADD  (runs under Rosetta 2 on Apple Silicon)
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <signal.h>
#include <setjmp.h>
#include <string.h>

static sigjmp_buf jb;
static volatile int gotsig;

static void handler(int s) { gotsig = s; siglongjmp(jb, 1); }

// returns 0 = ok, otherwise the signal number
static int try_atomic64(void *p) {
    gotsig = 0;
    if (sigsetjmp(jb, 1)) return gotsig;
    uint64_t v = 1;
#if defined(__aarch64__)
    __asm__ __volatile__("ldaddal %[v], %[v], [%[a]]"
                         : [v] "+r"(v) : [a] "r"(p) : "memory");
#elif defined(__x86_64__)
    __asm__ __volatile__("lock xaddq %[v], (%[a])"
                         : [v] "+r"(v) : [a] "r"(p) : "memory", "cc");
#else
#error unsupported
#endif
    return 0;
}

static int try_atomic32(void *p) {
    gotsig = 0;
    if (sigsetjmp(jb, 1)) return gotsig;
    uint32_t v = 1;
#if defined(__aarch64__)
    __asm__ __volatile__("ldaddal %w[v], %w[v], [%[a]]"
                         : [v] "+r"(v) : [a] "r"(p) : "memory");
#elif defined(__x86_64__)
    __asm__ __volatile__("lock xaddl %[v], (%[a])"
                         : [v] "+r"(v) : [a] "r"(p) : "memory", "cc");
#endif
    return 0;
}

int main(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = handler;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);
    sigaction(SIGILL, &sa, NULL);

    void *raw = NULL;
    if (posix_memalign(&raw, 64, 256) != 0) { perror("posix_memalign"); return 1; }
    memset(raw, 0, 256);

#if defined(__aarch64__)
    const char *arch = "arm64 (native, LDADDAL)";
#else
    const char *arch = "x86_64 (Rosetta 2, LOCK XADD)";
#endif
    printf("=== %s ===\n", arch);
    printf("base=%p (64-byte aligned)\n\n", raw);

    printf("%-8s %-10s %-24s %s\n", "offset", "size", "crosses 16B granule?", "result");
    for (int off = 0; off <= 16; off++) {
        char *p = (char *)raw + off;
        int cross8 = ((off & 15) + 8) > 16;
        int r8 = try_atomic64(p);
        printf("%-8d %-10s %-24s %s\n", off, "8 (64-bit)", cross8 ? "YES" : "no",
               r8 == 0 ? "ok" : (r8 == SIGBUS ? "SIGBUS" : (r8 == SIGSEGV ? "SIGSEGV" : "other signal")));
    }
    printf("\n");
    for (int off = 0; off <= 16; off++) {
        char *p = (char *)raw + off;
        int cross4 = ((off & 15) + 4) > 16;
        int r4 = try_atomic32(p);
        printf("%-8d %-10s %-24s %s\n", off, "4 (32-bit)", cross4 ? "YES" : "no",
               r4 == 0 ? "ok" : (r4 == SIGBUS ? "SIGBUS" : (r4 == SIGSEGV ? "SIGSEGV" : "other signal")));
    }
    return 0;
}
