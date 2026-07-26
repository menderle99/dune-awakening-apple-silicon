// Does Rosetta for Linux really execute AVX2 — or does it just not crash?
//
// `grep avx2 /proc/cpuinfo` proves nothing under Rosetta: the string is hardcoded.
// Not crashing proves nothing either: the compiler may have folded the instructions
// away at compile time. So this checks actual *results*, with an input value passed
// in at runtime to defeat constant folding.
//
// Build (needs zig, or any x86-64 cross toolchain):
//   zig cc -target x86_64-linux-musl -static -mavx2 -mfma -O1 -o avx2-verify avx2-verify.c
// Run inside an x86-64 container on the Apple Silicon VM:
//   ./avx2-verify 3
//
// Result on macOS 26.5.2 / M5 Max: all pass. Apple's documentation and the widely
// repeated "Rosetta cannot do AVX2" claim are outdated for macOS 26.

#include <immintrin.h>
#include <stdio.h>
#include <stdlib.h>

static int fails = 0;

static void check(const char *name, int got, int want) {
    if (got == want) {
        printf("  OK   %-26s = %d\n", name, got);
    } else {
        printf("  FAIL %-26s = %d (expected %d)\n", name, got, want);
        fails++;
    }
}

int main(int argc, char **argv) {
    int s = (argc > 1) ? atoi(argv[1]) : 3;   // runtime value, defeats constant folding
    int buf[8];

    puts("AVX2 instructions, results verified:");

    // vpmulld ymm: 32-bit integer multiply across 256 bits
    __m256i a = _mm256_set1_epi32(s);
    __m256i b = _mm256_set1_epi32(7);
    _mm256_storeu_si256((__m256i *)buf, _mm256_mullo_epi32(a, b));
    check("vpmulld", buf[0], s * 7);

    // vpaddd ymm
    _mm256_storeu_si256((__m256i *)buf, _mm256_add_epi32(a, b));
    check("vpaddd", buf[3], s + 7);

    // vpermd: cross-lane shuffle, AVX2-only
    int src[8]; for (int i = 0; i < 8; i++) src[i] = i * 10 + s;
    __m256i v = _mm256_loadu_si256((__m256i *)src);
    __m256i idx = _mm256_setr_epi32(7, 6, 5, 4, 3, 2, 1, 0);
    _mm256_storeu_si256((__m256i *)buf, _mm256_permutevar8x32_epi32(v, idx));
    check("vpermd (reverse)", buf[0], 70 + s);

    // vpbroadcastd: AVX2-only
    _mm256_storeu_si256((__m256i *)buf, _mm256_broadcastd_epi32(_mm_set1_epi32(s + 5)));
    check("vpbroadcastd", buf[6], s + 5);

    // vpsllvd: per-lane variable shifts, AVX2-only
    __m256i sh = _mm256_setr_epi32(0, 1, 2, 3, 4, 5, 6, 7);
    _mm256_storeu_si256((__m256i *)buf, _mm256_sllv_epi32(_mm256_set1_epi32(1), sh));
    check("vpsllvd (1<<5)", buf[5], 32);

    // vpgatherdd: gather, the poster child of AVX2
    int table[16]; for (int i = 0; i < 16; i++) table[i] = i * 100;
    __m256i gidx = _mm256_setr_epi32(1, 3, 5, 7, 9, 11, 13, 15);
    _mm256_storeu_si256((__m256i *)buf, _mm256_i32gather_epi32(table, gidx, 4));
    check("vpgatherdd", buf[4], 900);

    // vpermq: 64-bit cross-lane permutation, AVX2-only
    long long q[4] = {10, 20, 30, 40};
    __m256i qv = _mm256_loadu_si256((__m256i *)q);
    long long qout[4];
    _mm256_storeu_si256((__m256i *)qout, _mm256_permute4x64_epi64(qv, 0x1B));
    check("vpermq (reverse)", (int)qout[0], 40);

    // FMA: separate feature flag, advertised as present
    float f[8];
    __m256 x = _mm256_set1_ps((float)s), y = _mm256_set1_ps(2.0f), z = _mm256_set1_ps(1.0f);
    _mm256_storeu_ps(f, _mm256_fmadd_ps(x, y, z));
    check("vfmadd (s*2+1)", (int)f[0], s * 2 + 1);

    printf("\n%s (%d failures)\n", fails ? "FAILED" : "ALL PASSED", fails);
    return fails ? 1 : 0;
}
