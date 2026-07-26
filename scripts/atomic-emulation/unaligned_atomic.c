/* unaligned_atomic.c — SIGBUS emulation of unaligned lock-prefixed INC/DEC
 * for x86-64 binaries running under Rosetta for Linux.
 *
 * Purpose
 * -------
 * The Dune Awakening dedicated server executes
 *     lock incl (%rdi,%rax,2)        f0 ff 04 47
 * in FConditionalReplicationObjectTracker::MarkDirty on a uint16 array.
 * With odd RepIndex the 32-bit atomic lands on address % 4 == 2; whenever the
 * 4-byte access crosses a 16-byte granule (addr % 16 > 12), Rosetta raises
 * SIGBUS (BUS_ADRALN). This library catches exactly that fault, performs the
 * increment in software, sets the arithmetic flags, advances RIP past the
 * instruction and resumes — preserving the instruction's semantics instead
 * of dropping it (the old f0->90 byte patch lost increments and with them
 * property replication).
 *
 * Design notes / limitations (READ ME)
 * ------------------------------------
 * 1. Scope of emulation: only LOCK INC/DEC r/m{8,16,32,64} (opcodes FE /0-1,
 *    FF /0-1) with any ModRM/SIB addressing form, no segment/addr-size
 *    prefixes. Anything else — and any decode that does not EXACTLY match
 *    si_addr — is chained to the previously installed handler (UE/Breakpad)
 *    or re-raised with SIG_DFL. A mis-decoded fault would corrupt state, so
 *    we never guess. Additional lock-RMW forms can be added in emulate().
 *
 * 2. Atomicity: the software increment runs under a process-global spinlock
 *    (itself aligned, so its atomics are native). All *faulting* accesses
 *    serialize on it and are therefore atomic among themselves. They are NOT
 *    atomic against accesses to the same bytes that do not fault (aligned or
 *    within-granule accesses, which Rosetta executes natively). For the
 *    MarkDirty counter array this is the known residual fuzziness: 32-bit
 *    increments on a 16-bit stride overlap neighbouring indices anyway —
 *    unchanged from native x86 behaviour of this (buggy) game code.
 *
 * 3. Flags: INC/DEC set OF/SF/ZF/AF/PF and leave CF. We compute them for the
 *    operand size and patch EFLAGS in the ucontext, so code after the
 *    instruction sees correct flags.
 *
 * 4. Handler coexistence (UE/Breakpad installs its own SIGBUS handler AFTER
 *    us): we interpose sigaction(), __sigaction() and signal() via
 *    LD_PRELOAD. A later SIGBUS registration is recorded as our *fallback*
 *    (and the previous fallback returned as "old"), while our handler stays
 *    installed; the caller sees success. Faults we do not emulate are
 *    forwarded to the fallback, so UE crash reporting still works. Direct
 *    syscall(rt_sigaction) would bypass the interposer — glibc-internal and
 *    UE code paths use the libc wrapper, so this is acceptable.
 *
 * 5. Async-signal-safety: the handler uses only write(2), memcpy of a few
 *    bytes and lock-free/spinlock primitives. No malloc, no stdio. Debug
 *    output only when DUNE_ATOMIC_DEBUG=1 (env read once at load time).
 *    Deadlock safety: interposers block SIGBUS while they hold the fallback
 *    lock, so the handler can never spin on a lock its own thread holds.
 *
 * 6. Alternate stack: the handler is installed with SA_ONSTACK so it uses
 *    whatever sigaltstack the application configured for the current thread
 *    (UE sets one up per thread for its crash handler). Threads without an
 *    altstack simply run the (tiny) handler on their normal stack. The
 *    library installs a fallback altstack for the main thread only; per-
 *    thread stacks are intentionally left to the application.
 *
 * Build (must match the server: x86-64, glibc — image is Ubuntu 24.04/2.39):
 *   zig cc -target x86_64-linux-gnu.2.39 -shared -fPIC -O2 \
 *          -o unaligned_atomic.so unaligned_atomic.c
 * Use:
 *   LD_PRELOAD=/path/unaligned_atomic.so <server>
 */
#define _GNU_SOURCE
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <stdlib.h>
#include <errno.h>
#include <dlfcn.h>
#include <ucontext.h>

/* ------------------------------------------------------------------ */
/* globals                                                            */
/* ------------------------------------------------------------------ */

/* statistics, exported for tests/monitoring */
volatile uint64_t dune_ua_emulated_count __attribute__((aligned(64))) = 0;
volatile uint64_t dune_ua_chained_count  __attribute__((aligned(64))) = 0;

static int debug_enabled = 0;

/* global spinlock serializing all emulated RMWs (aligned => native atomic) */
static volatile int emu_lock __attribute__((aligned(64))) = 0;

/* fallback = handler the application believes is installed for SIGBUS */
static struct sigaction fallback;               /* protected by fb_lock+sigmask */
static volatile int fb_lock __attribute__((aligned(64))) = 0;

static int (*real_sigaction)(int, const struct sigaction *, struct sigaction *) = 0;

static void spin_lock(volatile int *l) {
    while (__atomic_exchange_n(l, 1, __ATOMIC_ACQUIRE))
        while (*l) __builtin_ia32_pause();
}
static void spin_unlock(volatile int *l) {
    __atomic_store_n(l, 0, __ATOMIC_RELEASE);
}

/* ------------------------------------------------------------------ */
/* async-signal-safe output helpers                                    */
/* ------------------------------------------------------------------ */
static void wr(const char *s) { (void)!write(2, s, strlen(s)); }
static void wrhex(const char *label, uint64_t v) {
    char b[16];
    for (int i = 15; i >= 0; i--) { int n = v & 0xf; b[i] = n < 10 ? '0'+n : 'a'+n-10; v >>= 4; }
    wr(label); wr("0x"); (void)!write(2, b, 16); wr("\n");
}
static void wrdec(const char *label, uint64_t v) {
    char b[24]; int i = 24;
    do { b[--i] = '0' + v % 10; v /= 10; } while (v);
    wr(label); (void)!write(2, b + i, 24 - i); wr("\n");
}

/* ------------------------------------------------------------------ */
/* x86-64 decode of  LOCK INC/DEC r/m{8,16,32,64}                      */
/* ------------------------------------------------------------------ */

typedef struct {
    uint64_t ea;        /* effective address                */
    int      len;       /* total instruction length         */
    int      opsize;    /* 1,2,4,8                          */
    int      is_dec;    /* 0 = inc, 1 = dec                 */
} decoded_t;

/* map x86 register number (with REX extension) to mcontext greg index */
static const int regmap[16] = {
    REG_RAX, REG_RCX, REG_RDX, REG_RBX, REG_RSP, REG_RBP, REG_RSI, REG_RDI,
    REG_R8,  REG_R9,  REG_R10, REG_R11, REG_R12, REG_R13, REG_R14, REG_R15
};

/* returns 1 on confident decode, 0 => caller must chain */
static int decode_lock_incdec(const uint8_t *ip, const greg_t *g, decoded_t *out) {
    int i = 0, have_lock = 0, opsize16 = 0;
    uint8_t rex = 0;

    /* legacy prefixes; bail on anything that changes addressing/semantics
       in a way we do not model */
    for (;;) {
        uint8_t b = ip[i];
        if (b == 0xf0)      { have_lock = 1; i++; }
        else if (b == 0x66) { opsize16 = 1; i++; }
        else if (b == 0x2e || b == 0x3e || b == 0x26 || b == 0x64 ||
                 b == 0x65 || b == 0x36 || b == 0x67 || b == 0xf2 || b == 0xf3)
            return 0;                        /* segment/addr-size/rep: bail */
        else break;
        if (i > 4) return 0;
    }
    if (!have_lock) return 0;
    if ((ip[i] & 0xf0) == 0x40) rex = ip[i++];   /* REX must precede opcode */

    uint8_t op = ip[i++];
    if (op != 0xfe && op != 0xff) return 0;      /* only INC/DEC groups     */

    uint8_t modrm = ip[i++];
    int mod = modrm >> 6, reg = (modrm >> 3) & 7, rm = modrm & 7;
    if (reg > 1)  return 0;                      /* /0 INC, /1 DEC only     */
    if (mod == 3) return 0;                      /* register form can't LOCK */

    int64_t disp = 0;
    uint64_t base = 0, index = 0;
    int scale = 0, riprel = 0, have_base = 0, have_index = 0;

    if (rm == 4) {                               /* SIB */
        uint8_t sib = ip[i++];
        scale = sib >> 6;
        int xreg = ((rex & 2) << 2) | ((sib >> 3) & 7);   /* REX.X */
        int breg = ((rex & 1) << 3) | (sib & 7);          /* REX.B */
        if (((sib >> 3) & 7) != 4 || (rex & 2)) {         /* index!=none */
            index = (uint64_t)g[regmap[xreg]];
            have_index = 1;
        }
        if ((sib & 7) == 5 && mod == 0) {
            disp = (int32_t)(ip[i] | ip[i+1]<<8 | ip[i+2]<<16 | (uint32_t)ip[i+3]<<24);
            i += 4;
        } else {
            base = (uint64_t)g[regmap[breg]];
            have_base = 1;
        }
    } else if (rm == 5 && mod == 0) {            /* RIP-relative */
        disp = (int32_t)(ip[i] | ip[i+1]<<8 | ip[i+2]<<16 | (uint32_t)ip[i+3]<<24);
        i += 4;
        riprel = 1;
    } else {
        base = (uint64_t)g[regmap[((rex & 1) << 3) | rm]];
        have_base = 1;
    }
    if (mod == 1) { disp += (int8_t)ip[i]; i += 1; }
    else if (mod == 2) {
        disp += (int32_t)(ip[i] | ip[i+1]<<8 | ip[i+2]<<16 | (uint32_t)ip[i+3]<<24);
        i += 4;
    }

    uint64_t ea = (uint64_t)disp;
    if (have_base)  ea += base;
    if (have_index) ea += index << scale;
    if (riprel)     ea += (uint64_t)g[REG_RIP] + (uint64_t)i;

    out->ea     = ea;
    out->len    = i;
    out->is_dec = (reg == 1);
    out->opsize = (op == 0xfe) ? 1 : (rex & 8) ? 8 : opsize16 ? 2 : 4;
    (void)have_base; (void)have_index;
    return 1;
}

/* ------------------------------------------------------------------ */
/* emulation                                                           */
/* ------------------------------------------------------------------ */

#define FL_CF 0x001ULL
#define FL_PF 0x004ULL
#define FL_AF 0x010ULL
#define FL_ZF 0x040ULL
#define FL_SF 0x080ULL
#define FL_OF 0x800ULL

static void emulate_incdec(const decoded_t *d, greg_t *g) {
    uint64_t val = 0, res;
    uint64_t szmask = (d->opsize == 8) ? ~0ULL : ((1ULL << (d->opsize * 8)) - 1);
    uint64_t signbit = 1ULL << (d->opsize * 8 - 1);
    void *p = (void *)(uintptr_t)d->ea;

    spin_lock(&emu_lock);
    memcpy(&val, p, d->opsize);                 /* unaligned plain load: ok  */
    res = (d->is_dec ? val - 1 : val + 1) & szmask;
    memcpy(p, &res, d->opsize);                 /* unaligned plain store: ok */
    spin_unlock(&emu_lock);

    /* flags: INC/DEC set OF SF ZF AF PF, preserve CF */
    uint64_t fl = (uint64_t)g[REG_EFL] & ~(FL_OF | FL_SF | FL_ZF | FL_AF | FL_PF);
    if (res == 0)          fl |= FL_ZF;
    if (res & signbit)     fl |= FL_SF;
    if (d->is_dec) {
        if (val == signbit)          fl |= FL_OF;   /* min_int - 1 */
        if ((val & 0xf) == 0x0)      fl |= FL_AF;
    } else {
        if (val == (signbit - 1))    fl |= FL_OF;   /* max_int + 1 */
        if ((val & 0xf) == 0xf)      fl |= FL_AF;
    }
    if (!(__builtin_popcount((unsigned)(res & 0xff)) & 1)) fl |= FL_PF;
    g[REG_EFL] = (greg_t)fl;

    g[REG_RIP] += d->len;
}

/* ------------------------------------------------------------------ */
/* chaining to the application's handler                               */
/* ------------------------------------------------------------------ */

static void chain_to_fallback(int sig, siginfo_t *si, void *ucv) {
    struct sigaction fb;

    __atomic_add_fetch(&dune_ua_chained_count, 1, __ATOMIC_RELAXED);

    spin_lock(&fb_lock);          /* safe: writers block SIGBUS while holding */
    fb = fallback;
    spin_unlock(&fb_lock);

    if ((fb.sa_flags & SA_SIGINFO) && fb.sa_sigaction) {
        fb.sa_sigaction(sig, si, ucv);
        return;                   /* if it returns, the insn retries */
    }
    if (!(fb.sa_flags & SA_SIGINFO) && fb.sa_handler != SIG_DFL &&
        fb.sa_handler != SIG_IGN && fb.sa_handler) {
        fb.sa_handler(sig);
        return;
    }
    /* SIG_DFL (or SIG_IGN, which would livelock on a hardware fault):
       restore default and return; the instruction re-faults and the kernel
       terminates the process with correct siginfo/core. */
    if (debug_enabled) wr("unaligned_atomic: unhandled SIGBUS -> SIG_DFL\n");
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    if (real_sigaction) real_sigaction(sig, &dfl, 0);
}

/* ------------------------------------------------------------------ */
/* the SIGBUS handler                                                  */
/* ------------------------------------------------------------------ */

static void bus_handler(int sig, siginfo_t *si, void *ucv) {
    ucontext_t *uc = (ucontext_t *)ucv;
    greg_t *g = uc->uc_mcontext.gregs;
    decoded_t d;

    /* only alignment faults with a valid fault address are candidates */
    if (si->si_code != BUS_ADRALN || !si->si_addr) {
        chain_to_fallback(sig, si, ucv);
        return;
    }
    /* decode the faulting instruction; on any doubt, chain */
    if (!decode_lock_incdec((const uint8_t *)(uintptr_t)g[REG_RIP], g, &d) ||
        d.ea != (uint64_t)(uintptr_t)si->si_addr) {
        chain_to_fallback(sig, si, ucv);
        return;
    }

    emulate_incdec(&d, g);
    __atomic_add_fetch(&dune_ua_emulated_count, 1, __ATOMIC_RELAXED);

    if (debug_enabled) {
        wr("unaligned_atomic: emulated ");
        wr(d.is_dec ? "dec" : "inc");
        wrhex(" @ea=", d.ea);
    }
}

/* ------------------------------------------------------------------ */
/* sigaction()/signal() interposition                                  */
/* ------------------------------------------------------------------ */

static void install_our_handler(struct sigaction *old_out) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = bus_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESTART | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    real_sigaction(SIGBUS, &sa, old_out);
}

/* update/read the fallback slot with SIGBUS blocked (deadlock safety) */
static void fallback_swap(const struct sigaction *newact, struct sigaction *oldact) {
    sigset_t blk, sav;
    sigemptyset(&blk); sigaddset(&blk, SIGBUS);
    pthread_sigmask(SIG_BLOCK, &blk, &sav);
    spin_lock(&fb_lock);
    if (oldact) *oldact = fallback;
    if (newact) fallback = *newact;
    spin_unlock(&fb_lock);
    pthread_sigmask(SIG_SETMASK, &sav, 0);
}

int sigaction(int signum, const struct sigaction *act, struct sigaction *oldact) {
    if (!real_sigaction)   /* interposer called before our constructor */
        real_sigaction = (int (*)(int, const struct sigaction *, struct sigaction *))
                         dlsym(RTLD_NEXT, "sigaction");
    if (signum != SIGBUS || !real_sigaction)
        return real_sigaction ? real_sigaction(signum, act, oldact) : -1;

    /* SIGBUS: record as fallback, keep our handler installed */
    fallback_swap(act, oldact);
    if (act && debug_enabled)
        wr("unaligned_atomic: intercepted sigaction(SIGBUS), kept our handler\n");
    /* make sure ours is (still) the real one — cheap re-install */
    if (act) install_our_handler(0);
    return 0;
}

int __sigaction(int signum, const struct sigaction *act, struct sigaction *oldact)
    __attribute__((alias("sigaction")));

sighandler_t signal(int signum, sighandler_t h) {
    if (signum != SIGBUS) {
        sighandler_t (*real_signal)(int, sighandler_t) =
            (sighandler_t (*)(int, sighandler_t))dlsym(RTLD_NEXT, "signal");
        return real_signal ? real_signal(signum, h) : SIG_ERR;
    }
    struct sigaction act, old;
    memset(&act, 0, sizeof act);
    act.sa_handler = h;
    act.sa_flags = SA_RESTART;          /* glibc signal() = BSD semantics */
    sigemptyset(&act.sa_mask);
    fallback_swap(&act, &old);
    if (debug_enabled)
        wr("unaligned_atomic: intercepted signal(SIGBUS), kept our handler\n");
    install_our_handler(0);
    return (old.sa_flags & SA_SIGINFO) ? (sighandler_t)old.sa_sigaction
                                       : old.sa_handler;
}

/* ------------------------------------------------------------------ */
/* init / fini                                                         */
/* ------------------------------------------------------------------ */

__attribute__((constructor))
static void ua_init(void) {
    const char *dbg = getenv("DUNE_ATOMIC_DEBUG");
    debug_enabled = dbg && dbg[0] == '1';

    real_sigaction = (int (*)(int, const struct sigaction *, struct sigaction *))
                     dlsym(RTLD_NEXT, "sigaction");
    if (!real_sigaction) { wr("unaligned_atomic: dlsym(sigaction) FAILED\n"); return; }

    /* altstack for the main thread (threads: application's own, see notes) */
    static char stk[64 * 1024] __attribute__((aligned(16)));  /* SIGSTKSZ is not
                                       a compile-time constant on glibc>=2.34 */
    stack_t ss = { .ss_sp = stk, .ss_size = sizeof stk, .ss_flags = 0 };
    stack_t cur;
    if (sigaltstack(0, &cur) != 0 || (cur.ss_flags & SS_DISABLE))
        sigaltstack(&ss, 0);

    struct sigaction prev;
    memset(&fallback, 0, sizeof fallback);
    fallback.sa_handler = SIG_DFL;
    install_our_handler(&prev);
    /* whatever was installed before us becomes the initial fallback */
    fallback_swap(&prev, 0);

    if (debug_enabled) wr("unaligned_atomic: installed SIGBUS emulation\n");
}

__attribute__((destructor))
static void ua_fini(void) {
    if (dune_ua_emulated_count || dune_ua_chained_count || debug_enabled) {
        wrdec("unaligned_atomic: emulated=", dune_ua_emulated_count);
        wrdec("unaligned_atomic: chained=",  dune_ua_chained_count);
    }
}
