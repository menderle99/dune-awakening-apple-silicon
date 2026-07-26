/* repro.c — proof harness for unaligned_atomic.so
 *
 * The counter lives at buf+14 of a 16-byte-aligned buffer: a 4-byte access
 * there crosses the 16-byte granule, which is exactly the case that SIGBUSes
 * under Rosetta for Linux (== the server crash in MarkDirty).
 *
 * Modes:
 *   crash        one `lock incl (%rdi,%rax,2)` at buf+14.
 *                Without LD_PRELOAD: dies with SIGBUS. With: prints value 1.
 *   flags        runs flag test vectors through the emulated instruction and
 *                checks OF/SF/ZF/AF/PF plus CF preservation (via LAHF/SETO).
 *   mt-lock N M  N threads x M `lock incl` on the same buf+14 counter.
 *                Correctness criterion: final value == N*M exactly.
 *   mt-nop  N M  same, but with the NOP-patched instruction form
 *                (90 ff 04 47 — what the old byte patch executes).
 *                Demonstrates lost increments.
 *   chain        installs its own SIGBUS handler AFTER the lib (through the
 *                interposed sigaction), then (1) proves emulation still works
 *                and (2) triggers a non-emulatable unaligned atomic
 *                (lock cmpxchg) and proves it arrives in the app handler.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <signal.h>
#include <setjmp.h>
#include <pthread.h>
#include <unistd.h>

/* exported by unaligned_atomic.so when preloaded; weak => 0 without it */
extern volatile uint64_t dune_ua_emulated_count __attribute__((weak));
extern volatile uint64_t dune_ua_chained_count  __attribute__((weak));

static uint8_t buf[32] __attribute__((aligned(16)));
#define OFF 14                      /* 14+4 > 16 -> crosses the granule */
#define IDX 7                       /* base + IDX*2 == base + 14        */

static uint32_t rd(void) { uint32_t v; memcpy(&v, buf + OFF, 4); return v; }
static void wrv(uint32_t v) { memcpy(buf + OFF, &v, 4); }

/* the exact server instruction: f0 ff 04 47  lock incl (%rdi,%rax,2) */
__attribute__((noinline)) static void inc_locked(void *base, uint64_t idx) {
    __asm__ volatile("lock incl (%[b],%[i],2)"
                     : : [b] "D"(base), [i] "a"(idx) : "memory", "cc");
}
/* the old byte patch: 90 ff 04 47  nop; incl (%rdi,%rax,2) — not atomic */
__attribute__((noinline)) static void inc_nopatch(void *base, uint64_t idx) {
    __asm__ volatile(".byte 0x90\n\tincl (%[b],%[i],2)"
                     : : [b] "D"(base), [i] "a"(idx) : "memory", "cc");
}

/* ---------------- flags ---------------- */
typedef struct { uint8_t of, sf, zf, af, pf, cf; } flags_t;

/* run lock incl at buf+OFF with CF pre-set, capture resulting flags */
__attribute__((noinline)) static flags_t probe_flags(void *base, uint64_t idx) {
    flags_t f; uint64_t a = idx; uint8_t of;
    __asm__ volatile(
        "stc\n\t"                          /* CF := 1 (inc must keep it)  */
        "lock incl (%[b],%%rax,2)\n\t"
        "seto %[of]\n\t"
        "lahf\n\t"                         /* AH = SF ZF 0 AF 0 PF 1 CF   */
        : [of] "=r"(of), "+a"(a)
        : [b] "D"(base)
        : "memory", "cc");
    uint8_t ah = (a >> 8) & 0xff;
    f.of = of;
    f.sf = (ah >> 7) & 1; f.zf = (ah >> 6) & 1; f.af = (ah >> 4) & 1;
    f.pf = (ah >> 2) & 1; f.cf = ah & 1;
    return f;
}

/* AF: Rosetta does not model AF at all — even natively executed `add`/
 * aligned `lock incl` report AF=0 (verified with afprobe.c). The handler
 * writes the architecturally correct AF into the ucontext, but it cannot be
 * observed through Rosetta. AF is only consumed by BCD instructions that do
 * not exist in 64-bit mode, so it is reported informationally, not scored. */
static int flags_case(uint32_t in, uint32_t exp_res,
                      int of, int sf, int zf, int af, int pf) {
    wrv(in);
    flags_t f = probe_flags(buf, IDX);
    uint32_t res = rd();
    int ok = res == exp_res && f.of == of && f.sf == sf && f.zf == zf &&
             f.pf == pf && f.cf == 1 /* preserved */;
    printf("  in=%08x -> res=%08x (exp %08x)  "
           "OF=%d/%d SF=%d/%d ZF=%d/%d PF=%d/%d CF=%d/1  [AF=%d arch=%d]  %s\n",
           in, res, exp_res, f.of, of, f.sf, sf, f.zf, zf,
           f.pf, pf, f.cf, f.af, af, ok ? "OK" : "FAIL");
    return ok;
}

/* ---------------- threads ---------------- */
static pthread_barrier_t bar;
struct targ { long m; int use_lock; };

static void *worker(void *p) {
    struct targ *t = p;
    pthread_barrier_wait(&bar);
    if (t->use_lock)
        for (long i = 0; i < t->m; i++) inc_locked(buf, IDX);
    else
        for (long i = 0; i < t->m; i++) inc_nopatch(buf, IDX);
    return 0;
}

static int run_mt(int n, long m, int use_lock) {
    pthread_t th[256];
    struct targ t = { m, use_lock };
    if (n > 256) return 1;
    wrv(0);
    pthread_barrier_init(&bar, 0, n);
    for (int i = 0; i < n; i++) pthread_create(&th[i], 0, worker, &t);
    for (int i = 0; i < n; i++) pthread_join(th[i], 0);
    uint64_t expect = (uint64_t)n * m, got = rd();
    printf("threads=%d iters=%ld  expected=%llu  got=%llu  lost=%lld  -> %s\n",
           n, m, (unsigned long long)expect, (unsigned long long)got,
           (long long)(expect - got),
           got == expect ? "EXACT" : "INCREMENTS LOST");
    if (&dune_ua_emulated_count)
        printf("emulated faults: %llu, chained: %llu\n",
               (unsigned long long)dune_ua_emulated_count,
               (unsigned long long)dune_ua_chained_count);
    return got == expect ? 0 : 1;
}

/* ---------------- chaining ---------------- */
static sigjmp_buf jb;
static volatile int app_handler_hits = 0;
static void app_handler(int sig, siginfo_t *si, void *uc) {
    (void)sig; (void)si; (void)uc;
    app_handler_hits++;
    siglongjmp(jb, 1);
}

static int run_chain(void) {
    struct sigaction sa, old;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = app_handler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGBUS, &sa, &old) != 0) { perror("sigaction"); return 1; }
    printf("app installed its own SIGBUS handler (through interposer)\n");

    /* 1: emulation must STILL work although the app 'replaced' the handler */
    wrv(41);
    inc_locked(buf, IDX);
    uint32_t v = rd();
    printf("emulation after app sigaction: 41+1=%u  %s\n", v,
           v == 42 ? "OK" : "FAIL (our handler was displaced!)");
    if (v != 42) return 1;

    /* 2: a lock-RMW form the decoder does not emulate (lock cmpxchg) must
       be chained to the app handler */
    if (sigsetjmp(jb, 1) == 0) {
        uint32_t expected = 0, desired = 1;
        __asm__ volatile("lock cmpxchgl %[d], (%[b],%[i],2)"
                         : "+a"(expected)
                         : [d] "r"(desired), [b] "r"(buf), [i] "r"((uint64_t)IDX)
                         : "memory", "cc");
        printf("lock cmpxchg did not fault -> chain not testable here\n");
        return 1;
    }
    printf("non-emulated fault chained to app handler: hits=%d  %s\n",
           app_handler_hits, app_handler_hits == 1 ? "OK" : "FAIL");

    /* 3: oldact round trip: reinstalling must report OUR app handler, not
       the library's */
    struct sigaction chk;
    sigaction(SIGBUS, &sa, &chk);
    int rt = (chk.sa_sigaction == app_handler);
    printf("oldact round-trip reports app handler: %s\n", rt ? "OK" : "FAIL");
    return (app_handler_hits == 1 && rt) ? 0 : 1;
}

/* ---------------- main ---------------- */
int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "crash";
    setvbuf(stdout, 0, _IONBF, 0);
    printf("mode=%s  buf=%p  target=%p (off %%16 = %d)  preload=%s\n",
           mode, (void *)buf, (void *)(buf + OFF), (int)((uintptr_t)(buf + OFF) & 15),
           &dune_ua_emulated_count ? "yes" : "no");

    if (!strcmp(mode, "crash")) {
        wrv(0);
        printf("executing lock incl at granule-crossing address...\n");
        inc_locked(buf, IDX);
        printf("survived, counter=%u %s\n", rd(), rd() == 1 ? "OK" : "FAIL");
        return rd() == 1 ? 0 : 1;
    }
    if (!strcmp(mode, "flags")) {
        int ok = 1;
        /* in, result, OF SF ZF AF PF (CF always preserved=1) */
        ok &= flags_case(0x00000000, 0x00000001, 0,0,0,0,0);
        ok &= flags_case(0xffffffff, 0x00000000, 0,0,1,1,1);
        ok &= flags_case(0x7fffffff, 0x80000000, 1,1,0,1,1);
        ok &= flags_case(0x0000000f, 0x00000010, 0,0,0,1,0);
        ok &= flags_case(0x000000fe, 0x000000ff, 0,0,0,0,1);
        printf("flags: %s\n", ok ? "ALL OK" : "FAIL");
        return ok ? 0 : 1;
    }
    if (!strcmp(mode, "mt-lock") && argc == 4)
        return run_mt(atoi(argv[2]), atol(argv[3]), 1);
    if (!strcmp(mode, "mt-nop") && argc == 4)
        return run_mt(atoi(argv[2]), atol(argv[3]), 0);
    if (!strcmp(mode, "chain"))
        return run_chain();

    fprintf(stderr, "usage: %s crash|flags|chain|mt-lock N M|mt-nop N M\n", argv[0]);
    return 2;
}
