// Host tests for LinovaKernel stage 1 (no Mac needed):
//   g++ -O2 -std=c++17 -I LinovaVM/Core LinovaVM/Core/kernel.cpp
//       tests/kernel_tests.cpp -o /tmp/kernel_tests && /tmp/kernel_tests
#include "kernel.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

int main() {
    // Arena: alignment, exhaustion, reset.
    {
        alignas(64) static uint8_t block[256];
        LkArena a;
        lk_arena_init(&a, block, sizeof(block));
        void *p1 = lk_arena_alloc(&a, 13, 8);
        void *p2 = lk_arena_alloc(&a, 32, 64);
        assert(p1 && p2);
        assert(((uintptr_t)p2 % 64) == 0);
        assert(lk_arena_alloc(&a, 1000, 8) == nullptr);
        assert(lk_arena_alloc(&a, 8, 3) == nullptr);  // bad align
        lk_arena_reset(&a);
        assert(lk_arena_used(&a) == 0);
        assert(lk_arena_alloc(&a, 256, 1) != nullptr);
    }
    // Hash: deterministic, seed/len sensitive, no crash on empty.
    {
        const uint8_t *s = (const uint8_t *)"LinovaVM";
        assert(lk_hash64(s, 8, 1) == lk_hash64(s, 8, 1));
        assert(lk_hash64(s, 8, 1) != lk_hash64(s, 8, 2));
        assert(lk_hash64(s, 8, 1) != lk_hash64(s, 7, 1));
        assert(lk_hash64(nullptr, 0, 0) != 0);
        std::vector<uint8_t> big(100000, 0xAB);
        assert(lk_hash64(big.data(), big.size(), 7) !=
               lk_hash64(big.data(), big.size() - 1, 7));
    }
    // Base64: round-trip all lengths 0..64, known vectors, rejects junk.
    {
        std::vector<uint8_t> in(64);
        for (int i = 0; i < 64; i++) in[i] = (uint8_t)(i * 37 + 5);
        for (size_t n = 0; n <= 64; n++) {
            char enc[128];
            size_t el = lk_b64_encode(in.data(), n, enc, sizeof(enc));
            assert(el == lk_b64_encoded_len(n));
            uint8_t dec[64];
            int64_t dl = lk_b64_decode(enc, el, dec, sizeof(dec));
            assert(dl == (int64_t)n);
            assert(memcmp(in.data(), dec, n) == 0);
        }
        char enc[16];
        assert(lk_b64_encode((const uint8_t *)"foo", 3, enc, sizeof(enc)) == 4);
        assert(memcmp(enc, "Zm9v", 4) == 0);
        uint8_t dec[16];
        assert(lk_b64_decode("Zm9v\n", 5, dec, sizeof(dec)) == 3);
        assert(lk_b64_decode("Zm9!", 4, dec, sizeof(dec)) == -1);
        assert(lk_b64_decode("Zg==Zg==", 8, dec, sizeof(dec)) == -1);
        assert(lk_b64_decode("Zh==", 4, dec, sizeof(dec)) == -1);  // bad pad bits
    }
    // UTF-8: ASCII, Cyrillic, emoji valid; overlong/surrogate/truncated not.
    {
        assert(lk_utf8_valid((const uint8_t *)"hello", 5));
        assert(lk_utf8_valid((const uint8_t *)"Гасан", 10));
        assert(lk_utf8_valid((const uint8_t *)"\xF0\x9F\x8E\xAE", 4));
        assert(!lk_utf8_valid((const uint8_t *)"\xC0\x80", 2));
        assert(!lk_utf8_valid((const uint8_t *)"\xED\xA0\x80", 3));
        assert(!lk_utf8_valid((const uint8_t *)"\xD0", 1));
        assert(!lk_utf8_valid((const uint8_t *)"\xFF", 1));
        assert(lk_utf8_valid(nullptr, 0));
    }
    // memmem.
    {
        const uint8_t *h = (const uint8_t *)"xxEND_MARKERyy";
        assert(lk_memmem(h, 14, (const uint8_t *)"END", 3) == 2);
        assert(lk_memmem(h, 14, (const uint8_t *)"ZZZ", 3) == -1);
        assert(lk_memmem(h, 14, (const uint8_t *)"", 0) == 0);
    }
    printf("kernel_tests: all passed\n");
    return 0;
}
