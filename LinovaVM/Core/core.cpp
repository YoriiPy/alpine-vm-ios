// LinovaVM low-level core implementation. See core.h.
//
// Assembly policy (user asked for asm everywhere it pays):
// real ARM64 inline asm is used where it beats intrinsics or
// where no intrinsic exists — prfm prefetch ahead of blit rows,
// crc32 instructions for snapshot/capsule hashing, cnt for
// dirty-tile population. Pixel copies themselves stay NEON
// intrinsics + memcpy: clang already emits optimal ld1/st1
// sequences for those, and hand asm there only risks the build.
// Every asm site is guarded by __aarch64__ so host tests compile.

#include "core.h"

#include <algorithm>
#include <atomic>
#include <cstring>
#include <ctime>

#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#define CORE_NEON 1
#else
#define CORE_NEON 0
#endif

namespace {

// Prefetch a cache line for reading. prfm has no NEON intrinsic;
// inline asm is the only way to emit it. Issued one row ahead in
// blit/copy loops so the next row is in L1/L2 when we reach it.
inline void prefetch_read(const void *p) {
#if defined(__aarch64__)
    __asm__ __volatile__("prfm pldl1keep, [%0]" ::"r"(p));
#else
    (void)p;
#endif
}

// Prefetch for write: bring the destination line into L1 in a
// writable state one row ahead, so the st1 sequence does not stall
// on a read-for-ownership miss (Grok guide 4.1).
inline void prefetch_write(const void *p) {
#if defined(__aarch64__)
    __asm__ __volatile__("prfm pstl1keep, [%0]" ::"r"(p));
#else
    (void)p;
#endif
}

// Perf counters: relaxed atomics, one fetch_add per API call.
std::atomic<uint64_t> g_perf_blit_calls{0}, g_perf_blit_bytes{0};
std::atomic<uint64_t> g_perf_copy_calls{0}, g_perf_copy_bytes{0};
std::atomic<uint64_t> g_perf_audio_calls{0}, g_perf_audio_frames{0};
std::atomic<uint64_t> g_perf_dirty_calls{0};
inline void perf_add(std::atomic<uint64_t> &a, uint64_t n) {
    a.fetch_add(n, std::memory_order_relaxed);
}

// Wide row copy. 64 bytes per iteration with NEON ld1/st1 via
// intrinsics; tail via memcpy. For rows >= 256 bytes memcpy's
// own NEON loop is already optimal, so we only hand-roll the
// small/medium rows where memcpy call overhead matters.
inline void copy_row(uint8_t *dst, const uint8_t *src, size_t bytes) {
#if CORE_NEON
    if (bytes >= 64 && bytes < 256) {
        size_t i = 0;
        // 128-byte unroll: two independent ld1/st1 groups in flight
        // hide load latency on medium rows (Grok guide 3.1).
        for (; i + 128 <= bytes; i += 128) {
            uint8x16x4_t a = vld1q_u8_x4(src + i);
            uint8x16x4_t b = vld1q_u8_x4(src + i + 64);
            vst1q_u8_x4(dst + i, a);
            vst1q_u8_x4(dst + i + 64, b);
        }
        for (; i + 64 <= bytes; i += 64) {
            uint8x16x4_t v = vld1q_u8_x4(src + i);
            vst1q_u8_x4(dst + i, v);
        }
        if (i < bytes) std::memcpy(dst + i, src + i, bytes - i);
        return;
    }
#endif
    std::memcpy(dst, src, bytes);
}

// Clip rect (x,y,w,h) to fb_w x fb_h in int64 so guest-controlled
// coordinates near INT_MIN/INT_MAX cannot overflow int arithmetic.
// On success returns true and the clipped origin/size; (ox,oy) is
// how many source pixels were skipped on the left/top.
inline bool clip_rect(int fb_w, int fb_h, int x, int y, int w, int h,
                      int *cx, int *cy, int *cw, int *ch,
                      int *ox, int *oy) {
    if (fb_w <= 0 || fb_h <= 0 || w <= 0 || h <= 0) return false;
    const int64_t x0 = std::max<int64_t>(x, 0);
    const int64_t y0 = std::max<int64_t>(y, 0);
    const int64_t x1 = std::min<int64_t>((int64_t)x + w, fb_w);
    const int64_t y1 = std::min<int64_t>((int64_t)y + h, fb_h);
    if (x1 <= x0 || y1 <= y0) return false;
    *cx = (int)x0; *cy = (int)y0;
    *cw = (int)(x1 - x0); *ch = (int)(y1 - y0);
    *ox = (int)(x0 - x); *oy = (int)(y0 - y);
    return true;
}

inline void move_row(uint8_t *dst, const uint8_t *src, size_t bytes) {
    // Overlap-safe: memmove is NEON-optimised in libSystem.
    std::memmove(dst, src, bytes);
}

}  // namespace

extern "C" {

void core_blit(uint8_t *fb, int fb_w, int fb_h,
               const uint8_t *src, int x, int y, int w, int h) {
    if (!fb || !src) return;
    // Clip on all four sides: a rect hanging off the left/top edge
    // must skip the corresponding source pixels, never write
    // before the framebuffer (stability: guest-controlled coords).
    int cx, cy, cw, rows, ox, oy;
    if (!clip_rect(fb_w, fb_h, x, y, w, h, &cx, &cy, &cw, &rows, &ox, &oy))
        return;
    const uint8_t *s0 = src + ((size_t)oy * w + ox) * 4;
    // Full-width rect (the common Raw frame: guest redraws the
    // whole screen) is one contiguous block in both buffers:
    // a single memcpy instead of `rows` row copies with a
    // prefetch and call overhead each (720 calls at 720p).
    perf_add(g_perf_blit_calls, 1);
    perf_add(g_perf_blit_bytes, (uint64_t)rows * cw * 4);
    if (cx == 0 && ox == 0 && cw == fb_w && w == fb_w) {
        std::memcpy(fb + (size_t)cy * fb_w * 4, s0,
                    (size_t)rows * fb_w * 4);
        return;
    }
    for (int r = 0; r < rows; ++r) {
        if (r + 1 < rows) {
            prefetch_read(s0 + (size_t)(r + 1) * w * 4);
            prefetch_write(fb + ((size_t)(cy + r + 1) * fb_w + cx) * 4);
        }
        if (r + 2 < rows) prefetch_read(s0 + (size_t)(r + 2) * w * 4);
        copy_row(fb + ((size_t)(cy + r) * fb_w + cx) * 4,
                 s0 + (size_t)r * w * 4, (size_t)cw * 4);
    }
}

void core_copy_rect(uint8_t *fb, int fb_w, int fb_h,
                    int sx, int sy, int dx, int dy, int w, int h) {
    if (!fb || w <= 0 || h <= 0 || fb_w <= 0 || fb_h <= 0) return;
    // Joint clip in int64 (guest coords): shifting the destination
    // window left/up must shift the source window by the same amount.
    int64_t gsx = sx, gsy = sy, gdx = dx, gdy = dy, gw = w, gh = h;
    if (gdx < 0) { gsx -= gdx; gw += gdx; gdx = 0; }
    if (gdy < 0) { gsy -= gdy; gh += gdy; gdy = 0; }
    if (gsx < 0) { gdx -= gsx; gw += gsx; gsx = 0; }
    if (gsy < 0) { gdy -= gsy; gh += gsy; gsy = 0; }
    gw = std::min({gw, (int64_t)fb_w - gdx, (int64_t)fb_w - gsx});
    gh = std::min({gh, (int64_t)fb_h - gdy, (int64_t)fb_h - gsy});
    if (gw <= 0 || gh <= 0) return;
    sx = (int)gsx; sy = (int)gsy; dx = (int)gdx; dy = (int)gdy;
    const int row_bytes = (int)gw * 4;
    const int rows = (int)gh;
    perf_add(g_perf_copy_calls, 1);
    perf_add(g_perf_copy_bytes, (uint64_t)rows * row_bytes);
    // Full-width vertical scroll (terminal/log output): source
    // and destination are both contiguous, one memmove does
    // the whole shift overlap-safely.
    if (sx == 0 && dx == 0 && gw == fb_w) {
        std::memmove(fb + (size_t)dy * fb_w * 4,
                     fb + (size_t)sy * fb_w * 4,
                     (size_t)rows * fb_w * 4);
        return;
    }
    // Overlap: copy away from the overlap direction.
    if (dy > sy) {
        for (int r = rows - 1; r >= 0; --r) {
            if (r > 0) prefetch_read(fb + ((size_t)(sy + r - 1) * fb_w + sx) * 4);
            move_row(fb + ((size_t)(dy + r) * fb_w + dx) * 4,
                     fb + ((size_t)(sy + r) * fb_w + sx) * 4,
                     (size_t)row_bytes);
        }
    } else {
        for (int r = 0; r < rows; ++r) {
            if (r + 1 < rows)
                prefetch_read(fb + ((size_t)(sy + r + 1) * fb_w + sx) * 4);
            move_row(fb + ((size_t)(dy + r) * fb_w + dx) * 4,
                     fb + ((size_t)(sy + r) * fb_w + sx) * 4,
                     (size_t)row_bytes);
        }
    }
}

void core_dirty_reset(CoreDirty *d) { if (d) d->valid = 0; }

void core_dirty_add(CoreDirty *d, int fb_w, int fb_h,
                    int x, int y, int w, int h) {
    if (!d) return;
    perf_add(g_perf_dirty_calls, 1);
    int cx, cy, cw, ch, ox, oy;
    if (!clip_rect(fb_w, fb_h, x, y, w, h, &cx, &cy, &cw, &ch, &ox, &oy))
        return;
    if (!d->valid) {
        d->x0 = cx; d->y0 = cy; d->x1 = cx + cw; d->y1 = cy + ch;
        d->valid = 1;
        return;
    }
    d->x0 = std::min(d->x0, cx);
    d->y0 = std::min(d->y0, cy);
    d->x1 = std::max(d->x1, cx + cw);
    d->y1 = std::max(d->y1, cy + ch);
}

int core_pointer_msg(uint8_t *out, int x, int y, uint8_t buttons) {
    if (!out) return 0;
    out[0] = 5; out[1] = buttons;
    out[2] = (uint8_t)(x >> 8); out[3] = (uint8_t)x;
    out[4] = (uint8_t)(y >> 8); out[5] = (uint8_t)y;
    return 6;
}

int core_key_msg(uint8_t *out, uint32_t keysym, int down) {
    if (!out) return 0;
    out[0] = 4; out[1] = down ? 1 : 0; out[2] = 0; out[3] = 0;
    out[4] = (uint8_t)(keysym >> 24); out[5] = (uint8_t)(keysym >> 16);
    out[6] = (uint8_t)(keysym >> 8);  out[7] = (uint8_t)keysym;
    return 8;
}

int core_type_msgs(uint8_t *out, const uint32_t *keysyms, int count) {
    if (!out || !keysyms || count <= 0) return 0;
    int n = 0;
    for (int i = 0; i < count; ++i) {
        n += core_key_msg(out + n, keysyms[i], 1);
        n += core_key_msg(out + n, keysyms[i], 0);
    }
    return n;
}

CoreFPS core_fps_make(void) { CoreFPS f{}; return f; }

void core_fps_push(CoreFPS *f, uint64_t now_ns) {
    if (!f) return;
    f->head &= 127;
    if (f->count < 0) f->count = 0;
    if (f->count > 128) f->count = 128;
    f->ts[f->head] = now_ns;
    f->head = (f->head + 1) & 127;
    if (f->count < 128) ++f->count;
}

double core_fps_value(const CoreFPS *f, uint64_t now_ns) {
    if (!f) return 0;
    const uint64_t window = 1000000000ull;  // 1 s
    const int count = std::min(std::max(f->count, 0), 128);
    int n = 0;
    for (int i = 0; i < count; ++i) {
        int idx = (f->head - 1 - i) & 127;
        // A timestamp in the future (clock step) counts as fresh,
        // not as unsigned-underflow ancient.
        if (f->ts[idx] <= now_ns && now_ns - f->ts[idx] > window) break;
        ++n;
    }
    return (double)n;
}

struct CoreRing {
    uint8_t *buf;
    size_t cap;
    size_t head;  // read pos
    size_t tail;  // write pos
    size_t size;
};

CoreRing *core_ring_create(size_t capacity) {
    if (capacity == 0) return nullptr;  // write/drain divide by cap
    auto *r = new CoreRing;
    r->buf = new uint8_t[capacity];
    r->cap = capacity;
    r->head = r->tail = r->size = 0;
    return r;
}

void core_ring_destroy(CoreRing *r) {
    if (!r) return;
    delete[] r->buf;
    delete r;
}

void core_ring_write(CoreRing *r, const uint8_t *data, size_t len) {
    if (!r || !data || len == 0 || r->cap == 0) return;
    if (len >= r->cap) {  // keep only the newest capacity bytes
        data += len - r->cap;
        len = r->cap;
        r->head = r->tail = 0;
        r->size = 0;
    }
    size_t first = std::min(len, r->cap - r->tail);
    std::memcpy(r->buf + r->tail, data, first);
    if (len > first) std::memcpy(r->buf, data + first, len - first);
    r->tail = (r->tail + len) % r->cap;
    r->size = std::min(r->cap, r->size + len);
    if (r->size == r->cap) r->head = r->tail;  // oldest overwritten
}

size_t core_ring_drain(CoreRing *r, uint8_t *out, size_t cap) {
    if (!r || !out || cap == 0 || r->cap == 0) return 0;
    size_t n = std::min(cap, r->size);
    size_t first = std::min(n, r->cap - r->head);
    std::memcpy(out, r->buf + r->head, first);
    if (n > first) std::memcpy(out + first, r->buf, n - first);
    r->head = (r->head + n) % r->cap;
    r->size -= n;
    return n;
}

size_t core_ring_pending(const CoreRing *r) { return r ? r->size : 0; }

uint64_t core_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

}  // extern "C"

// ---- Assembly-supercharged extras --------------------------------------
// Declared in core.h via the same C ABI; the header stays the
// single surface Swift sees (see docs/BOOST.md "Ассемблер").
extern "C" {

// CRC32C (Castagnoli) with the ARM crc32 instructions: one
// instruction per 8 bytes, no table, no NEON setup. Used for
// snapshot/capsule integrity checks. No intrinsic-free C loop
// comes close; __crc32cd intrinsic exists but the asm form
// avoids header/feature-test friction in the Xcode build.
uint32_t core_crc32c(const uint8_t *data, size_t len, uint32_t crc) {
    if (!data) return crc;
#if defined(__aarch64__)
    uint32_t c = crc;
    while (len >= 8) {
        uint64_t v;
        std::memcpy(&v, data, 8);
        __asm__("crc32cx %w0, %w0, %x1" : "+r"(c) : "r"(v));
        data += 8; len -= 8;
    }
    while (len--) {
        __asm__("crc32cb %w0, %w0, %w1" : "+r"(c) : "r"((uint32_t)*data++));
    }
    return c;
#else
    // Host-test fallback: table-free bitwise CRC32C.
    uint32_t c = crc;
    for (size_t i = 0; i < len; ++i) {
        c ^= data[i];
        for (int k = 0; k < 8; ++k)
            c = (c >> 1) ^ (0x82F63B78u & (uint32_t)-(int32_t)(c & 1));
    }
    return c;
#endif
}

// Population count of a dirty-tile bitmask via NEON cnt + addv:
// counts set tiles in a 64-bit mask in 3 instructions. Used to
// decide partial vs full texture upload by dirty-tile ratio.
int core_popcount64(uint64_t mask) {
#if CORE_NEON
    uint8x8_t v = vcreate_u8(mask);
    uint8x8_t c = vcnt_u8(v);
    return (int)vaddv_u8(c);
#else
    return __builtin_popcountll(mask);
#endif
}

// Mark dirty tiles: fb split into 64x64 tiles, one bit per tile
// in a caller mask array (row-major, tiles_x per row). Returns
// number of newly dirtied tiles. Tile granularity is the combo:
// union-rect uploads waste bytes on diagonal changes, per-tile
// uploads waste calls on full-screen changes; the caller picks
// by popcount ratio.
int core_dirty_tiles(uint64_t *mask, int tiles_x, int fb_w, int fb_h,
                     int x, int y, int w, int h) {
    // tiles_x must cover the whole frame width, else tile indices
    // alias into the next row's bits (or past the mask).
    if (!mask || fb_w <= 0 || fb_h <= 0 || (int64_t)tiles_x * 64 < fb_w)
        return 0;
    int cx, cy, cw, ch, ox, oy;
    if (!clip_rect(fb_w, fb_h, x, y, w, h, &cx, &cy, &cw, &ch, &ox, &oy))
        return 0;
    const int tx0 = cx >> 6, ty0 = cy >> 6;
    const int tx1 = (cx + cw - 1) >> 6, ty1 = (cy + ch - 1) >> 6;
    int added = 0;
    for (int ty = ty0; ty <= ty1; ++ty) {
        for (int tx = tx0; tx <= tx1; ++tx) {
            int idx = ty * tiles_x + tx;
            uint64_t bit = 1ull << (idx & 63);
            uint64_t &word = mask[idx >> 6];
            if (!(word & bit)) { word |= bit; ++added; }
        }
    }
    return added;
}

int core_dirty_tile_count(const uint64_t *mask, int words) {
    if (!mask || words <= 0) return 0;
    int n = 0;
    for (int i = 0; i < words; ++i) n += core_popcount64(mask[i]);
    return n;
}

// Merge dirty tiles into upload rectangles. Per tile row, adjacent
// dirty tiles form one horizontal run; a run identical in x/w to a
// run ending exactly one row above extends that rectangle downward
// instead of starting a new one. A full-screen change therefore
// collapses to a single rectangle (one replace call, same as the
// union), while diagonal changes stay a few small rectangles.
int core_dirty_runs(const uint64_t *mask, int tiles_x, int tiles_y,
                    int fb_w, int fb_h, CoreRect *out, int out_cap) {
    if (!mask || !out || tiles_x <= 0 || tiles_y <= 0 ||
        fb_w <= 0 || fb_h <= 0 || out_cap < 0)
        return -1;
    if ((int64_t)tiles_x * 64 < fb_w || (int64_t)tiles_y * 64 < fb_h)
        return -1;  // mask layout does not cover the frame
    int count = 0;
    // Candidate rects that can still grow into the next row:
    // only rects created or merged in the previous row. The
    // old code rescanned every rect from all previous rows
    // for every run — O(runs^2), ~125k iterations/frame on
    // checkerboard dirt at 2560x1600. Indices live in fixed
    // stack arrays; past the cap we fall back to scanning
    // all rects (still correct, just the old price).
    int cand[1024], next_cand[1024];
    int cand_count = 0;
    bool cand_overflow = false;
    for (int ty = 0; ty < tiles_y; ++ty) {
        const int y = ty << 6;
        const int rh = std::min(64, fb_h - y);
        if (rh <= 0) break;
        int next_count = 0;
        int tx = 0;
        while (tx < tiles_x) {
            int idx = ty * tiles_x + tx;
            if (!(mask[idx >> 6] & (1ull << (idx & 63)))) { ++tx; continue; }
            int tx0 = tx;
            while (tx < tiles_x) {
                int i2 = ty * tiles_x + tx;
                if (!(mask[i2 >> 6] & (1ull << (i2 & 63)))) break;
                ++tx;
            }
            const int x = tx0 << 6;
            const int rw = std::min((tx - tx0) << 6, fb_w - x);
            if (rw <= 0) continue;
            // Vertical merge with an identical run above.
            int merged_idx = -1;
            if (!cand_overflow) {
                for (int i = 0; i < cand_count; ++i) {
                    CoreRect &r = out[cand[i]];
                    if (r.x == x && r.w == rw && r.y + r.h == y) {
                        r.h += rh;
                        merged_idx = cand[i];
                        break;
                    }
                }
            } else {
                for (int i = 0; i < count; ++i) {
                    if (out[i].x == x && out[i].w == rw &&
                        out[i].y + out[i].h == y) {
                        out[i].h += rh;
                        merged_idx = i;
                        break;
                    }
                }
            }
            if (merged_idx >= 0) {
                if (next_count < 1024)
                    next_cand[next_count++] = merged_idx;
                else
                    cand_overflow = true;
                continue;
            }
            if (count >= out_cap) return -1;
            out[count] = CoreRect{x, y, rw, rh};
            if (next_count < 1024)
                next_cand[next_count++] = count;
            else
                cand_overflow = true;
            ++count;
        }
        cand_count = next_count;
        for (int i = 0; i < next_count; ++i) cand[i] = next_cand[i];
    }
    return count;
}

// Pick the cheapest upload by bytes. Each extra texture.replace
// call is charged 16384 px (64 KB) of equivalent copy work — a
// deliberately conservative price for a driver call, so tiles win
// only when they save real bytes (diagonal changes), never for a
// few percent. Full frame wins ties against a near-full union:
// same bytes, and it also heals any missed dirty bookkeeping.
int core_choose_upload(int64_t union_px, int64_t tile_px, int runs,
                       int64_t full_px) {
    if (full_px <= 0 || (union_px <= 0 && tile_px <= 0)) return 0;
    const int64_t kCallPx = 16384;
    // Compare without adding the call charge to a pixel area, so
    // absurd inputs near INT64_MAX cannot overflow into a win.
    int64_t best = full_px;
    int plan = 3;
    if (union_px > 0 && union_px < best - kCallPx) {
        best = union_px + kCallPx;
        plan = 1;
    }
    if (tile_px > 0 && runs > 0 && tile_px < best &&
        (int64_t)runs < (best - tile_px) / kCallPx + 1 &&
        tile_px + (int64_t)runs * kCallPx < best) {
        plan = 2;
    }
    return plan;
}

}  // extern "C"

// ---- Guest audio ring (see core.h) ------------------------------------
// SPSC: writer thread owns tail, render thread owns head. Indices
// are monotonic frame counters (mask applied on access), so fill
// is tail-head with no full/empty ambiguity. The struct itself is
// C++ (atomics); only the C ABI above crosses into Swift.
struct CoreAudioRing {
    int16_t *buf;              // interleaved stereo, cap * 2
    size_t cap;                // power of two, frames
    size_t mask;
    std::atomic<size_t> head;  // render-owned read counter
    std::atomic<size_t> tail;  // writer-owned write counter
    std::atomic<size_t> target;
    std::atomic<uint64_t> underruns;
    std::atomic<uint64_t> dropped;
    bool primed;               // render thread only
    uint64_t underruns_seen;   // writer thread only (decay)
};

namespace {

// Convert n interleaved s16 stereo frames to deinterleaved
// float32, exact 1/32768 scale. NEON: vld2 deinterleaves in the
// load, vcvt converts 8-wide; tail scalar.
inline void audio_convert(const int16_t *src, float *left,
                          float *right, size_t n) {
    size_t i = 0;
#if CORE_NEON
    const float32x4_t scale = vdupq_n_f32(1.0f / 32768.0f);
    // 16-frame unroll: two independent vld2 groups (Grok 3.3).
    for (; i + 16 <= n; i += 16) {
        int16x8x2_t a = vld2q_s16(src + i * 2);
        int16x8x2_t b = vld2q_s16(src + (i + 8) * 2);
        vst1q_f32(left + i, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(a.val[0]))), scale));
        vst1q_f32(left + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_high_s16(a.val[0]))), scale));
        vst1q_f32(right + i, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(a.val[1]))), scale));
        vst1q_f32(right + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_high_s16(a.val[1]))), scale));
        vst1q_f32(left + i + 8, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(b.val[0]))), scale));
        vst1q_f32(left + i + 12, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_high_s16(b.val[0]))), scale));
        vst1q_f32(right + i + 8, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(b.val[1]))), scale));
        vst1q_f32(right + i + 12, vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_high_s16(b.val[1]))), scale));
    }
    for (; i + 8 <= n; i += 8) {
        int16x8x2_t v = vld2q_s16(src + i * 2);
        float32x4_t l0 = vcvtq_f32_s32(vmovl_s16(vget_low_s16(v.val[0])));
        float32x4_t l1 = vcvtq_f32_s32(vmovl_s16(vget_high_s16(v.val[0])));
        float32x4_t r0 = vcvtq_f32_s32(vmovl_s16(vget_low_s16(v.val[1])));
        float32x4_t r1 = vcvtq_f32_s32(vmovl_s16(vget_high_s16(v.val[1])));
        vst1q_f32(left + i, vmulq_f32(l0, scale));
        vst1q_f32(left + i + 4, vmulq_f32(l1, scale));
        vst1q_f32(right + i, vmulq_f32(r0, scale));
        vst1q_f32(right + i + 4, vmulq_f32(r1, scale));
    }
#endif
    for (; i < n; ++i) {
        left[i] = (float)src[i * 2] * (1.0f / 32768.0f);
        right[i] = (float)src[i * 2 + 1] * (1.0f / 32768.0f);
    }
}

}  // namespace

extern "C" {

CoreAudioRing *core_audio_create(size_t capacity_frames,
                                 size_t target_frames) {
    if (capacity_frames == 0) return nullptr;
    size_t cap = 1024;
    while (cap < capacity_frames) cap <<= 1;
    auto *r = new CoreAudioRing;
    r->buf = new int16_t[cap * 2]();
    r->cap = cap;
    r->mask = cap - 1;
    r->head.store(0);
    r->tail.store(0);
    r->target.store(std::min(target_frames, cap / 2));
    r->underruns.store(0);
    r->dropped.store(0);
    r->primed = false;
    r->underruns_seen = 0;
    return r;
}

void core_audio_destroy(CoreAudioRing *r) {
    if (!r) return;
    delete[] r->buf;
    delete r;
}

size_t core_audio_write(CoreAudioRing *r, const int16_t *frames,
                        size_t frame_count) {
    if (!r || !frames || frame_count == 0) return 0;
    const size_t tail = r->tail.load(std::memory_order_relaxed);
    const size_t head = r->head.load(std::memory_order_acquire);
    const size_t space = r->cap - (tail - head);
    size_t n = std::min(frame_count, space);
    if (n < frame_count)
        r->dropped.fetch_add(frame_count - n,
                             std::memory_order_relaxed);
    if (n == 0) return 0;
    const size_t pos = tail & r->mask;
    const size_t first = std::min(n, r->cap - pos);
    std::memcpy(r->buf + pos * 2, frames, first * 2 * sizeof(int16_t));
    if (n > first)
        std::memcpy(r->buf, frames + first * 2,
                    (n - first) * 2 * sizeof(int16_t));
    r->tail.store(tail + n, std::memory_order_release);
    return n;
}

size_t core_audio_render(CoreAudioRing *r, float *left, float *right,
                         size_t frame_count) {
    if (!r || !left || !right || frame_count == 0) return 0;
    perf_add(g_perf_audio_calls, 1);
    perf_add(g_perf_audio_frames, frame_count);
    size_t head = r->head.load(std::memory_order_relaxed);
    const size_t tail = r->tail.load(std::memory_order_acquire);
    size_t fill = tail - head;
    const size_t target = r->target.load(std::memory_order_relaxed);

    if (!r->primed) {
        if (fill < target) {  // still priming: silence
            std::memset(left, 0, frame_count * sizeof(float));
            std::memset(right, 0, frame_count * sizeof(float));
            return 0;
        }
        r->primed = true;
    }
    // Resync after a stall/burst: fill far above target means
    // delay already accumulated; skip down to target + 10 ms
    // (480 frames at 48 kHz) instead of playing stale audio.
    if (fill > target + 1440) {
        const size_t skip = fill - (target + 480);
        head += skip;
        fill -= skip;
        r->dropped.fetch_add(skip, std::memory_order_relaxed);
    }
    const size_t n = std::min(frame_count, fill);
    size_t done = 0;
    while (done < n) {
        const size_t pos = (head + done) & r->mask;
        const size_t run = std::min(n - done, r->cap - pos);
        audio_convert(r->buf + pos * 2, left + done, right + done, run);
        done += run;
    }
    if (n < frame_count) {
        std::memset(left + n, 0, (frame_count - n) * sizeof(float));
        std::memset(right + n, 0, (frame_count - n) * sizeof(float));
        // Underrun: re-prime with a 5 ms larger target (cap
        // 3840 frames = 80 ms at 48 kHz) so crackle does not
        // repeat at the same jitter level.
        r->primed = false;
        r->underruns.fetch_add(1, std::memory_order_relaxed);
        const size_t raised = std::min(target + 240, (size_t)3840);
        r->target.store(raised, std::memory_order_relaxed);
    }
    r->head.store(head + n, std::memory_order_release);
    return n;
}

size_t core_audio_fill(const CoreAudioRing *r) {
    if (!r) return 0;
    return r->tail.load(std::memory_order_acquire) -
           r->head.load(std::memory_order_acquire);
}

size_t core_audio_target(const CoreAudioRing *r) {
    return r ? r->target.load(std::memory_order_relaxed) : 0;
}

uint64_t core_audio_underruns(const CoreAudioRing *r) {
    return r ? r->underruns.load(std::memory_order_relaxed) : 0;
}

uint64_t core_audio_dropped(const CoreAudioRing *r) {
    return r ? r->dropped.load(std::memory_order_relaxed) : 0;
}

void core_audio_decay(CoreAudioRing *r, size_t step_frames,
                      size_t floor_frames) {
    if (!r) return;
    const uint64_t u = r->underruns.load(std::memory_order_relaxed);
    if (u != r->underruns_seen) {  // jitter still biting: hold
        r->underruns_seen = u;
        return;
    }
    const size_t target = r->target.load(std::memory_order_relaxed);
    if (target > floor_frames) {
        const size_t lowered =
            target > floor_frames + step_frames
                ? target - step_frames
                : floor_frames;
        r->target.store(lowered, std::memory_order_relaxed);
    }
}


CorePacer core_pacer_make(void) {
    CorePacer p;
    p.ema_transfer_ns = 0;
    p.ema_gap_ns = 0;
    p.last_arrival_ns = 0;
    p.samples = 0;
    return p;
}

static uint64_t ema_quarter(uint64_t ema, uint64_t sample) {
    return sample >= ema ? ema + (sample - ema) / 4
                         : ema - (ema - sample) / 4;
}

void core_pacer_observe(CorePacer *p, uint64_t transfer_ns,
                        uint64_t arrival_ns) {
    if (!p) return;
    const uint64_t kMaxSampleNs = 50'000'000;
    if (transfer_ns > kMaxSampleNs) transfer_ns = kMaxSampleNs;
    if (p->samples == 0) {
        p->ema_transfer_ns = transfer_ns;
    } else {
        p->ema_transfer_ns =
            ema_quarter(p->ema_transfer_ns, transfer_ns);
        if (arrival_ns > p->last_arrival_ns) {
            uint64_t gap = arrival_ns - p->last_arrival_ns;
            const uint64_t kMaxGapNs = 200'000'000;
            if (gap > kMaxGapNs) gap = kMaxGapNs;
            p->ema_gap_ns = p->ema_gap_ns == 0
                ? gap
                : ema_quarter(p->ema_gap_ns, gap);
        }
    }
    p->last_arrival_ns = arrival_ns;
    if (p->samples < 1000000) p->samples++;
}

uint64_t core_pacer_delay_ns(const CorePacer *p, uint64_t now_ns,
                             uint64_t last_publish_ns,
                             uint64_t interval_ns) {
    if (!p || p->samples < 2 || interval_ns == 0) return 0;
    // Latency guard: only pace a guest that outruns the cap.
    if (p->ema_gap_ns == 0
        || p->ema_gap_ns >= interval_ns * 4 / 5) return 0;
    if (p->ema_transfer_ns >= interval_ns) return 0;
    const uint64_t slot_ns = last_publish_ns + interval_ns;
    if (slot_ns <= p->ema_transfer_ns) return 0;
    const uint64_t request_ns = slot_ns - p->ema_transfer_ns;
    if (request_ns <= now_ns) return 0;
    const uint64_t delay = request_ns - now_ns;
    const uint64_t kMaxDelayNs = 40'000'000;
    return delay > kMaxDelayNs ? kMaxDelayNs : delay;
}

// ---- Lock-free input queue (see core.h) -------------------------------
// Monotonic head/tail counters (never wrap in practice), slot =
// counter & mask, empty head==tail, full tail-head==cap. Each
// counter is written by one thread only, so no CAS: producer
// writes the slot, then tail.store(release); consumer
// tail.load(acquire), reads, head.store(release); producer
// head.load(acquire) before overwriting a slot. Each side caches
// the other's counter and only re-reads it when the ring looks
// full/empty, so the common path touches no foreign cache line.
// head and tail sit on separate 128-byte lines (Apple Silicon
// line size) for the same reason.
struct CoreInputQueue {
    CoreInputEvent *slots;
    size_t cap;   // power of two
    size_t mask;
    alignas(128) std::atomic<uint64_t> tail;  // producer-owned
    uint64_t cached_head;                     // producer only
    alignas(128) std::atomic<uint64_t> head;  // consumer-owned
    uint64_t cached_tail;                     // consumer only
    std::atomic<uint64_t> dropped;
};

CoreInputQueue *core_input_create(size_t capacity) {
    if (capacity == 0) return nullptr;
    size_t cap = 16;
    while (cap < capacity) cap <<= 1;
    auto *q = new CoreInputQueue;
    q->slots = new CoreInputEvent[cap]();
    q->cap = cap;
    q->mask = cap - 1;
    q->tail.store(0, std::memory_order_relaxed);
    q->head.store(0, std::memory_order_relaxed);
    q->cached_head = 0;
    q->cached_tail = 0;
    q->dropped.store(0, std::memory_order_relaxed);
    return q;
}

void core_input_destroy(CoreInputQueue *q) {
    if (!q) return;
    delete[] q->slots;
    delete q;
}

int core_input_push(CoreInputQueue *q, CoreInputEvent ev) {
    if (!q) return 0;
    const uint64_t tail = q->tail.load(std::memory_order_relaxed);
    if (tail - q->cached_head >= q->cap) {
        q->cached_head = q->head.load(std::memory_order_acquire);
        if (tail - q->cached_head >= q->cap) {
            q->dropped.fetch_add(1, std::memory_order_relaxed);
            return 0;
        }
    }
    q->slots[tail & q->mask] = ev;
    q->tail.store(tail + 1, std::memory_order_release);
    return 1;
}

int core_input_drain_msgs(CoreInputQueue *q, uint8_t *out,
                          int out_cap, int max_events,
                          int *events_out) {
    if (events_out) *events_out = 0;
    if (!q || !out || out_cap < 6 || max_events <= 0) return 0;
    uint64_t head = q->head.load(std::memory_order_relaxed);
    // Drain is batched, so always refresh tail: a stale cached
    // tail would leave fresh events for a later drain that may
    // never be scheduled. (Producer side keeps its cache: a
    // stale head only looks fuller and refreshes on full.)
    q->cached_tail = q->tail.load(std::memory_order_acquire);
    uint64_t avail = q->cached_tail - head;
    if (avail > (uint64_t)max_events) avail = (uint64_t)max_events;
    int bytes = 0;
    int consumed = 0;
    // A pointer event is emitted only when the next event is not
    // a same-buttons pointer (coalesce to last position) — so
    // hold one pending pointer while scanning.
    bool have_pending = false;
    CoreInputEvent pending{};
    // consumed counts an event only once its effect is emitted
    // or it was collapsed away; a pending pointer that cannot
    // flush (out full) stays queued for the next drain.
    auto flush_pending = [&]() -> bool {
        if (!have_pending) return true;
        if (bytes + 6 > out_cap) return false;
        bytes += core_pointer_msg(out + bytes, pending.x,
                                  pending.y, pending.buttons);
        have_pending = false;
        consumed++;
        return true;
    };
    for (uint64_t i = 0; i < avail; i++) {
        const CoreInputEvent ev = q->slots[(head + i) & q->mask];
        if (ev.type == 1 && have_pending
            && ev.buttons == pending.buttons) {
            pending = ev;  // collapse move, keep last position
            consumed++;    // the superseded position
            continue;
        }
        if (!flush_pending()) break;
        if (ev.type == 1) {
            pending = ev;
            have_pending = true;
        } else if (ev.type == 2 || ev.type == 3) {
            if (bytes + 8 > out_cap) break;
            bytes += core_key_msg(out + bytes, ev.keysym,
                                  ev.type == 2 ? 1 : 0);
            consumed++;
        } else {
            consumed++;  // unknown type: skip, never wedge queue
        }
    }
    flush_pending();
    if (consumed > 0) {
        head += (uint64_t)consumed;
        q->head.store(head, std::memory_order_release);
    }
    if (events_out) *events_out = consumed;
    return bytes;
}

size_t core_input_pending(const CoreInputQueue *q) {
    if (!q) return 0;
    const uint64_t tail = q->tail.load(std::memory_order_acquire);
    const uint64_t head = q->head.load(std::memory_order_acquire);
    return (size_t)(tail - head);
}

uint64_t core_input_dropped(const CoreInputQueue *q) {
    if (!q) return 0;
    return q->dropped.load(std::memory_order_relaxed);
}

}  // extern "C"

extern "C" {
void core_perf_stats(CorePerfStats *out) {
    if (!out) return;
    out->blit_calls = g_perf_blit_calls.load(std::memory_order_relaxed);
    out->blit_bytes = g_perf_blit_bytes.load(std::memory_order_relaxed);
    out->copy_rect_calls = g_perf_copy_calls.load(std::memory_order_relaxed);
    out->copy_rect_bytes = g_perf_copy_bytes.load(std::memory_order_relaxed);
    out->audio_render_calls = g_perf_audio_calls.load(std::memory_order_relaxed);
    out->audio_frames = g_perf_audio_frames.load(std::memory_order_relaxed);
    out->dirty_add_calls = g_perf_dirty_calls.load(std::memory_order_relaxed);
}
void core_perf_reset(void) {
    g_perf_blit_calls.store(0, std::memory_order_relaxed);
    g_perf_blit_bytes.store(0, std::memory_order_relaxed);
    g_perf_copy_calls.store(0, std::memory_order_relaxed);
    g_perf_copy_bytes.store(0, std::memory_order_relaxed);
    g_perf_audio_calls.store(0, std::memory_order_relaxed);
    g_perf_audio_frames.store(0, std::memory_order_relaxed);
    g_perf_dirty_calls.store(0, std::memory_order_relaxed);
}
}  // extern "C"
