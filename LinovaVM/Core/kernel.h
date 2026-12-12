// LinovaKernel: our own low-level layer for the special edition.
//
// Goal: replace generic dependencies and Foundation hot paths with
// small, auditable C++17 + ARM64 asm/NEON primitives tuned for
// exactly what LinovaVM does (framebuffer, serial, guest files,
// snapshots, AI features). No allocator in hot loops, no exceptions,
// no RTTI, C ABI only. Swift stays UI/control; everything per-byte,
// per-pixel or per-event migrates here stage by stage (docs/SPECIAL.md).
//
// Stage 1 (this file): arena allocator, fast hash, base64 codec,
// UTF-8 validation, byte search. Additive only: nothing in the app
// calls these yet, so the current build cannot regress.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- Arena ------------------------------------------------------------
// Bump allocator over a caller-owned block: O(1) alloc, O(1) reset,
// zero fragmentation, no per-object free. For per-frame/per-transfer
// scratch that today goes through malloc/Data. Alignment up to 64.
// Returns NULL when the block is exhausted (never grows, never traps).
typedef struct {
    uint8_t *base;
    size_t cap;
    size_t used;
} LkArena;

void lk_arena_init(LkArena *a, void *block, size_t cap);
void *lk_arena_alloc(LkArena *a, size_t bytes, size_t align);
void lk_arena_reset(LkArena *a);
size_t lk_arena_used(const LkArena *a);

// ---- Hash -------------------------------------------------------------
// 64-bit avalanche hash (wyhash-style mum mixing, our constants):
// snapshot fingerprints, AI pattern keys, dirty-tile signatures.
// Reads 8 bytes/step; tail handled without over-read. NULL -> seed mix.
uint64_t lk_hash64(const uint8_t *data, size_t len, uint64_t seed);

// ---- Base64 -----------------------------------------------------------
// Guest file transfer rides serial base64 (GuestFiles). Own codec:
// encode writes no newlines; decode ignores whitespace, rejects any
// other invalid byte and bad padding instead of Foundation's lenient
// skip-unknown behaviour (a corrupted transfer must fail loudly).
// lk_b64_encoded_len: exact output size. Encode returns bytes written
// (0 if out_cap too small). Decode returns bytes written or -1.
size_t lk_b64_encoded_len(size_t len);
size_t lk_b64_encode(const uint8_t *in, size_t len, char *out, size_t out_cap);
int64_t lk_b64_decode(const char *in, size_t len, uint8_t *out, size_t out_cap);

// ---- UTF-8 ------------------------------------------------------------
// Validate guest serial/console text before it reaches Swift String
// (lossy conversion today can hide corruption). NEON fast path for
// pure-ASCII runs on arm64. Returns 1 valid, 0 invalid.
int lk_utf8_valid(const uint8_t *data, size_t len);

// ---- Byte search ------------------------------------------------------
// Find needle (serial markers, milestone scan) without Foundation.
// First-byte skip + memcmp; needle_len 0 returns 0. -1 = not found.
int64_t lk_memmem(const uint8_t *hay, size_t hay_len,
                  const uint8_t *needle, size_t needle_len);

#ifdef __cplusplus
}
#endif
