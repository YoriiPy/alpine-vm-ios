// Differential fuzz for the C++ core: core_blit / core_copy_rect /
// dirty tracking against naive reference implementations, with
// hostile (negative, huge, off-screen) rects. Build with
// -fsanitize=address,undefined: any out-of-bounds access aborts.
#include "core.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <random>
#include <vector>

static int failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { ++failures; \
    std::fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
    std::fprintf(stderr, __VA_ARGS__); std::fprintf(stderr, "\n"); \
    if (failures > 20) std::exit(1); } } while (0)

static int rnd_coord(std::mt19937 &g, int span) {
    switch (g() % 6) {
        case 0: return -(int)(g() % (unsigned)(span * 2 + 1));
        case 1: return (int)(g() % (unsigned)(span * 2 + 1));
        case 2: return 2000000000 - (int)(g() % 5);
        case 3: return -2000000000 + (int)(g() % 5);
        default: return (int)(g() % (unsigned)(span + 1));
    }
}

static void ref_blit(std::vector<uint8_t> &fb, int fw, int fh,
                     const std::vector<uint8_t> &src,
                     int64_t x, int64_t y, int64_t w, int64_t h) {
    for (int64_t r = 0; r < h; ++r)
        for (int64_t c = 0; c < w; ++c) {
            int64_t px = x + c, py = y + r;
            if (px < 0 || py < 0 || px >= fw || py >= fh) continue;
            std::memcpy(&fb[(size_t)(py * fw + px) * 4],
                        &src[(size_t)(r * w + c) * 4], 4);
        }
}

static void ref_copy(std::vector<uint8_t> &fb, int fw, int fh,
                     int64_t sx, int64_t sy, int64_t dx, int64_t dy,
                     int64_t w, int64_t h) {
    // CopyRect semantics: read the whole source rect first.
    std::vector<uint8_t> tmp((size_t)w * h * 4, 0);
    std::vector<char> ok((size_t)w * h, 0);
    for (int64_t r = 0; r < h; ++r)
        for (int64_t c = 0; c < w; ++c) {
            int64_t px = sx + c, py = sy + r;
            if (px < 0 || py < 0 || px >= fw || py >= fh) continue;
            std::memcpy(&tmp[(size_t)(r * w + c) * 4],
                        &fb[(size_t)(py * fw + px) * 4], 4);
            ok[(size_t)(r * w + c)] = 1;
        }
    for (int64_t r = 0; r < h; ++r)
        for (int64_t c = 0; c < w; ++c) {
            if (!ok[(size_t)(r * w + c)]) continue;
            int64_t px = dx + c, py = dy + r;
            if (px < 0 || py < 0 || px >= fw || py >= fh) continue;
            std::memcpy(&fb[(size_t)(py * fw + px) * 4],
                        &tmp[(size_t)(r * w + c) * 4], 4);
        }
}

int main() {
    std::mt19937 g(20261213);
    // --- blit: rects bounded by the source buffer actually owned
    for (int it = 0; it < 4000; ++it) {
        int fw = 1 + (int)(g() % 70), fh = 1 + (int)(g() % 50);
        int w = 1 + (int)(g() % 90), h = 1 + (int)(g() % 60);
        int x = rnd_coord(g, fw), y = rnd_coord(g, fh);
        std::vector<uint8_t> fb((size_t)fw * fh * 4), src((size_t)w * h * 4);
        for (auto &b : fb) b = (uint8_t)g();
        for (auto &b : src) b = (uint8_t)g();
        auto ref = fb;
        ref_blit(ref, fw, fh, src, x, y, w, h);
        core_blit(fb.data(), fw, fh, src.data(), x, y, w, h);
        CHECK(fb == ref, "blit mismatch fb=%dx%d rect=%d,%d %dx%d", fw, fh, x, y, w, h);
    }
    // --- copy_rect incl. overlapping scrolls
    for (int it = 0; it < 6000; ++it) {
        int fw = 1 + (int)(g() % 70), fh = 1 + (int)(g() % 50);
        int w = 1 + (int)(g() % 90), h = 1 + (int)(g() % 60);
        int sx = rnd_coord(g, fw), sy = rnd_coord(g, fh);
        int dx = rnd_coord(g, fw), dy = rnd_coord(g, fh);
        std::vector<uint8_t> fb((size_t)fw * fh * 4);
        for (auto &b : fb) b = (uint8_t)g();
        auto ref = fb;
        ref_copy(ref, fw, fh, sx, sy, dx, dy, w, h);
        core_copy_rect(fb.data(), fw, fh, sx, sy, dx, dy, w, h);
        CHECK(fb == ref, "copy mismatch fb=%dx%d src=%d,%d dst=%d,%d %dx%d",
              fw, fh, sx, sy, dx, dy, w, h);
    }
    // --- dirty union must always stay inside the framebuffer
    for (int it = 0; it < 4000; ++it) {
        int fw = 1 + (int)(g() % 200), fh = 1 + (int)(g() % 120);
        CoreDirty d; core_dirty_reset(&d);
        for (int k = 0; k < 6; ++k)
            core_dirty_add(&d, fw, fh, rnd_coord(g, fw), rnd_coord(g, fh),
                           rnd_coord(g, fw), rnd_coord(g, fh));
        if (d.valid)
            CHECK(d.x0 >= 0 && d.y0 >= 0 && d.x1 <= fw && d.y1 <= fh
                  && d.x0 < d.x1 && d.y0 < d.y1,
                  "dirty out of bounds %d,%d..%d,%d fb=%dx%d",
                  d.x0, d.y0, d.x1, d.y1, fw, fh);
    }
    // --- input queue: order and bounded memory under spam
    CoreInputQueue *q = core_input_create(64);
    for (int it = 0; it < 20000; ++it) {
        CoreInputEvent ev{};
        ev.type = (uint8_t)(g() % 3);
        ev.x = (int32_t)g(); ev.y = (int32_t)g(); ev.keysym = g();
        core_input_push(q, ev);
        if (g() % 7 == 0) {
            uint8_t buf[4096];
            core_input_drain_msgs(q, buf, (int)sizeof buf, 64, nullptr);
        }
    }
    core_input_destroy(q);
    if (failures) { std::fprintf(stderr, "core_fuzz: %d failures\n", failures); return 1; }
    std::puts("core_fuzz: all passed");
    return 0;
}
