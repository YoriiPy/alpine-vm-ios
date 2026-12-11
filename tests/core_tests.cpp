// Host tests for the C++ core (no Mac needed):
//   g++ -O2 -std=c++17 -I AlpineVM/Core AlpineVM/Core/core.cpp
//       tests/core_tests.cpp -o /tmp/core_tests && /tmp/core_tests
// Covers the dirty-tile upload plan: run merging (horizontal +
// vertical), clipping at frame edges, plan choice by byte cost,
// and the byte savings of the diagonal-change case that motivated
// tiles over the union rect.
#include "core.h"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

namespace {

struct Mask {
    int fb_w, fb_h, tiles_x, tiles_y;
    std::vector<uint64_t> words;
    explicit Mask(int w, int h) : fb_w(w), fb_h(h) {
        tiles_x = (w + 63) / 64;
        tiles_y = (h + 63) / 64;
        words.assign((tiles_x * tiles_y + 63) / 64, 0);
    }
    void dirty(int x, int y, int w, int h) {
        core_dirty_tiles(words.data(), tiles_x, fb_w, fb_h, x, y, w, h);
    }
    int runs(CoreRect *out, int cap) const {
        return core_dirty_runs(words.data(), tiles_x, tiles_y,
                               fb_w, fb_h, out, cap);
    }
    int tiles() const {
        return core_dirty_tile_count(words.data(), (int)words.size());
    }
};

int64_t area(const CoreRect *r, int n) {
    int64_t a = 0;
    for (int i = 0; i < n; ++i) a += (int64_t)r[i].w * r[i].h;
    return a;
}

void test_empty() {
    Mask m(1280, 720);
    CoreRect out[8];
    assert(m.runs(out, 8) == 0);
    assert(m.tiles() == 0);
    assert(core_choose_upload(0, 0, 0, 1280 * 720) == 0);
}

void test_single_tile() {
    Mask m(1280, 720);
    m.dirty(100, 100, 10, 10);  // inside tile (1,1)
    CoreRect out[8];
    assert(m.runs(out, 8) == 1);
    assert(out[0].x == 64 && out[0].y == 64);
    assert(out[0].w == 64 && out[0].h == 64);
}

void test_horizontal_and_vertical_merge() {
    Mask m(1280, 720);
    m.dirty(0, 0, 192, 128);  // 3x2 tiles -> one rect
    CoreRect out[8];
    assert(m.runs(out, 8) == 1);
    assert(out[0].w == 192 && out[0].h == 128);
    // L-shape: row below only under first tile -> second rect.
    m.dirty(0, 128, 64, 64);
    assert(m.runs(out, 8) == 2);
}

void test_full_screen_one_rect() {
    Mask m(1280, 720);
    m.dirty(0, 0, 1280, 720);
    CoreRect out[512];
    int n = m.runs(out, 512);
    assert(n == 1);
    assert(out[0].w == 1280 && out[0].h == 720);
    // Full change: plan must be full frame, not tiles.
    assert(core_choose_upload(1280 * 720, area(out, n), n,
                              1280 * 720) == 3);
}

void test_edge_clipping() {
    Mask m(960, 540);  // games profile: 540 not multiple of 64
    m.dirty(900, 500, 60, 40);
    CoreRect out[8];
    int n = m.runs(out, 8);
    assert(n == 1);
    assert(out[0].x == 896 && out[0].y == 448);
    assert(out[0].x + out[0].w == 960);
    assert(out[0].y + out[0].h == 540);
}

void test_diagonal_savings() {
    // Cursor top-left + clock bottom-right: union = whole frame,
    // tiles = two 64x64 rects. This is the case tiles exist for.
    Mask m(1280, 720);
    m.dirty(8, 8, 16, 16);
    m.dirty(1240, 690, 32, 20);
    CoreRect out[8];
    int n = m.runs(out, 8);
    assert(n == 2);
    int64_t tile_px = area(out, n);
    int64_t union_px = 1280LL * 720;
    std::printf("diagonal: union %lld KB, tiles %lld KB, %.0fx less\n",
                (long long)(union_px * 4 / 1024),
                (long long)(tile_px * 4 / 1024),
                (double)union_px / (double)tile_px);
    assert(core_choose_upload(union_px, tile_px, n, union_px) == 2);
}

void test_plan_choices() {
    const int64_t full = 1280LL * 720;
    // Small local change: union (exact rect) beats tile padding.
    assert(core_choose_upload(32 * 32, 64 * 64, 1, full) == 1);
    // Near-full union: full frame heals bookkeeping, same cost.
    assert(core_choose_upload(full - 1000, full, 1, full) == 3);
    // Many scattered tiles: call overhead kills the tile plan.
    assert(core_choose_upload(200000, 100000, 40, full) == 1);
}

void test_cap_overflow() {
    Mask m(1280, 720);
    for (int i = 0; i < 10; ++i) m.dirty(i * 128, 0, 8, 8);
    CoreRect out[4];
    assert(m.runs(out, 4) == -1);  // caller falls back to union
}

void test_crc_and_fps_still_work() {
    const uint8_t data[] = "123456789";
    // CRC32C check value for "123456789" with init ^0 / final ^0
    // convention used here (raw crc register): known vector.
    uint32_t c = core_crc32c(data, 9, 0xFFFFFFFFu) ^ 0xFFFFFFFFu;
    assert(c == 0xE3069283u);
    CoreFPS f = core_fps_make();
    for (int i = 0; i < 60; ++i)
        core_fps_push(&f, 1000000000ull + (uint64_t)i * 16666666ull);
    double fps = core_fps_value(&f, 2000000000ull);
    assert(fps > 55 && fps <= 60);
}

}  // namespace

int main() {
    test_empty();
    test_single_tile();
    test_horizontal_and_vertical_merge();
    test_full_screen_one_rect();
    test_edge_clipping();
    test_diagonal_savings();
    test_plan_choices();
    test_cap_overflow();
    test_crc_and_fps_still_work();
    std::printf("core_tests: all passed\n");
    return 0;
}
