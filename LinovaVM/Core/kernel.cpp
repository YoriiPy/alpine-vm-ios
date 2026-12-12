// LinovaKernel stage 1: see kernel.h. C++17, no exceptions/RTTI,
// no allocation. ARM64 paths use NEON intrinsics / crc-style asm
// where they pay; scalar fallbacks keep host tests meaningful.
#include "kernel.h"

#include <string.h>

#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#define LK_NEON 1
#else
#define LK_NEON 0
#endif

// ---- Arena ------------------------------------------------------------

void lk_arena_init(LkArena *a, void *block, size_t cap) {
    if (!a) return;
    a->base = (uint8_t *)block;
    a->cap = block ? cap : 0;
    a->used = 0;
}

void *lk_arena_alloc(LkArena *a, size_t bytes, size_t align) {
    if (!a || !a->base || bytes == 0) return nullptr;
    if (align == 0 || align > 64 || (align & (align - 1)) != 0) return nullptr;
    uintptr_t cur = (uintptr_t)(a->base + a->used);
    uintptr_t aligned = (cur + (align - 1)) & ~(uintptr_t)(align - 1);
    size_t pad = (size_t)(aligned - cur);
    if (pad > a->cap - a->used || bytes > a->cap - a->used - pad) return nullptr;
    a->used += pad + bytes;
    return (void *)aligned;
}

void lk_arena_reset(LkArena *a) {
    if (a) a->used = 0;
}

size_t lk_arena_used(const LkArena *a) {
    return a ? a->used : 0;
}

// ---- Hash -------------------------------------------------------------

static inline uint64_t lk_mum(uint64_t a, uint64_t b) {
    __uint128_t r = (__uint128_t)a * b;
    return (uint64_t)r ^ (uint64_t)(r >> 64);
}

static inline uint64_t lk_load64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return v;
}

uint64_t lk_hash64(const uint8_t *data, size_t len, uint64_t seed) {
    static const uint64_t S0 = 0xa0761d6478bd642full;
    static const uint64_t S1 = 0xe7037ed1a0b428dbull;
    uint64_t h = seed ^ S0 ^ (uint64_t)len;
    if (!data) return lk_mum(h, S1);
    while (len >= 16) {
        h = lk_mum(lk_load64(data) ^ S1, lk_load64(data + 8) ^ h);
        data += 16;
        len -= 16;
    }
    if (len >= 8) {
        h = lk_mum(lk_load64(data) ^ S1, h);
        data += 8;
        len -= 8;
    }
    if (len) {
        uint64_t tail = 0;
        memcpy(&tail, data, len);
        h = lk_mum(tail ^ S0, h);
    }
    return lk_mum(h, S1);
}

// ---- Base64 -----------------------------------------------------------

static const char kB64[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

size_t lk_b64_encoded_len(size_t len) {
    return ((len + 2) / 3) * 4;
}

size_t lk_b64_encode(const uint8_t *in, size_t len, char *out, size_t out_cap) {
    if (!in || !out) return 0;
    size_t need = lk_b64_encoded_len(len);
    if (out_cap < need) return 0;
    size_t i = 0, o = 0;
    while (i + 3 <= len) {
        uint32_t v = ((uint32_t)in[i] << 16) | ((uint32_t)in[i + 1] << 8) | in[i + 2];
        out[o++] = kB64[(v >> 18) & 63];
        out[o++] = kB64[(v >> 12) & 63];
        out[o++] = kB64[(v >> 6) & 63];
        out[o++] = kB64[v & 63];
        i += 3;
    }
    size_t rem = len - i;
    if (rem == 1) {
        uint32_t v = (uint32_t)in[i] << 16;
        out[o++] = kB64[(v >> 18) & 63];
        out[o++] = kB64[(v >> 12) & 63];
        out[o++] = '=';
        out[o++] = '=';
    } else if (rem == 2) {
        uint32_t v = ((uint32_t)in[i] << 16) | ((uint32_t)in[i + 1] << 8);
        out[o++] = kB64[(v >> 18) & 63];
        out[o++] = kB64[(v >> 12) & 63];
        out[o++] = kB64[(v >> 6) & 63];
        out[o++] = '=';
    }
    return o;
}

static int lk_b64_val(char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

int64_t lk_b64_decode(const char *in, size_t len, uint8_t *out, size_t out_cap) {
    if (!in || !out) return -1;
    uint32_t acc = 0;
    int acc_bits = 0;
    int pad = 0;
    size_t o = 0;
    for (size_t i = 0; i < len; i++) {
        char c = in[i];
        if (c == ' ' || c == '\n' || c == '\r' || c == '\t') continue;
        if (c == '=') { pad++; continue; }
        if (pad) return -1;  // data after padding
        int v = lk_b64_val(c);
        if (v < 0) return -1;
        acc = (acc << 6) | (uint32_t)v;
        acc_bits += 6;
        if (acc_bits >= 8) {
            acc_bits -= 8;
            if (o >= out_cap) return -1;
            out[o++] = (uint8_t)(acc >> acc_bits);
        }
    }
    if (pad > 2) return -1;
    // Leftover bits must be zero padding bits, else corruption.
    if (acc_bits && (acc & ((1u << acc_bits) - 1))) return -1;
    return (int64_t)o;
}

// ---- UTF-8 ------------------------------------------------------------

int lk_utf8_valid(const uint8_t *data, size_t len) {
    if (!data) return len == 0;
    size_t i = 0;
#if LK_NEON
    // ASCII fast path: 16 bytes at a time, any high bit -> scalar.
    while (i + 16 <= len) {
        uint8x16_t v = vld1q_u8(data + i);
        if (vmaxvq_u8(v) < 0x80) { i += 16; continue; }
        break;
    }
#endif
    while (i < len) {
        uint8_t c = data[i];
        if (c < 0x80) { i++; continue; }
        uint32_t cp;
        size_t extra;
        if ((c & 0xE0) == 0xC0) { cp = c & 0x1F; extra = 1; if (cp < 2) return 0; }
        else if ((c & 0xF0) == 0xE0) { cp = c & 0x0F; extra = 2; }
        else if ((c & 0xF8) == 0xF0) { cp = c & 0x07; extra = 3; if (cp > 4) return 0; }
        else return 0;
        if (i + extra >= len) return 0;
        for (size_t k = 1; k <= extra; k++) {
            uint8_t cc = data[i + k];
            if ((cc & 0xC0) != 0x80) return 0;
            cp = (cp << 6) | (cc & 0x3F);
        }
        // Overlong, surrogates, beyond U+10FFFF.
        if (extra == 2 && cp < 0x800) return 0;
        if (extra == 3 && cp < 0x10000) return 0;
        if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
        i += extra + 1;
    }
    return 1;
}

// ---- Byte search ------------------------------------------------------

int64_t lk_memmem(const uint8_t *hay, size_t hay_len,
                  const uint8_t *needle, size_t needle_len) {
    if (!hay || !needle || needle_len == 0) return needle_len == 0 ? 0 : -1;
    if (needle_len > hay_len) return -1;
    size_t last = hay_len - needle_len;
    for (size_t i = 0; i <= last; i++) {
        const uint8_t *hit = (const uint8_t *)memchr(hay + i, needle[0], last - i + 1);
        if (!hit) return -1;
        i = (size_t)(hit - hay);
        if (memcmp(hay + i, needle, needle_len) == 0) return (int64_t)i;
    }
    return -1;
}
