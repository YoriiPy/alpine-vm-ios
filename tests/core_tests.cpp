// Host tests for the C++ core (no Mac needed):
//   g++ -O2 -std=c++17 -I LinovaVM/Core LinovaVM/Core/core.cpp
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
#include <thread>
#include <chrono>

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

void test_blit_clipping() {
    // Rect hanging off the left/top edge: source pixels for the
    // off-screen part are skipped, nothing writes before fb.
    uint8_t fb[4 * 4 * 4] = {};
    uint8_t src[4 * 4 * 4];
    for (int i = 0; i < 16; ++i) src[i * 4] = (uint8_t)i;
    core_blit(fb, 4, 4, src, -2, -1, 4, 4);
    // fb(0,0) must be src pixel (2,1) = index 6.
    assert(fb[0] == 6);
    assert(fb[4] == 7);          // fb(1,0) = src(3,1)
    assert(fb[4 * 4] == 10);     // fb(0,1) = src(2,2)
    // Fully off-screen and degenerate sizes are no-ops.
    uint8_t before[sizeof fb];
    std::memcpy(before, fb, sizeof fb);
    core_blit(fb, 4, 4, src, 100, 100, 4, 4);
    core_blit(fb, 4, 4, src, 0, 0, 0, 4);
    core_blit(fb, 4, 4, src, 0, 0, 4, -1);
    assert(std::memcmp(before, fb, sizeof fb) == 0);
    // Full-width contiguous path: whole frame, then a band.
    uint8_t fb2[4 * 4 * 4] = {};
    core_blit(fb2, 4, 4, src, 0, 0, 4, 4);
    assert(std::memcmp(fb2, src, sizeof fb2) == 0);
    uint8_t band[4 * 2 * 4];
    for (int i = 0; i < 8; ++i) band[i * 4] = (uint8_t)(100 + i);
    core_blit(fb2, 4, 4, band, 0, 1, 4, 2);
    assert(fb2[0] == 0 && fb2[16] == 100 && fb2[32] == 104);
    assert(fb2[48] == 12);  // last row untouched
}

void test_copy_rect_clipping() {
    uint8_t fb[4 * 4 * 4] = {};
    for (int i = 0; i < 16; ++i) fb[i * 4] = (uint8_t)i;
    // Move 4x4 from (0,0) to (-2,-2): only bottom-right 2x2 of
    // the source lands, at fb (0..1, 0..1).
    core_copy_rect(fb, 4, 4, 0, 0, -2, -2, 4, 4);
    assert(fb[0] == 10);         // src(2,2)
    assert(fb[4] == 11);         // src(3,2)
    assert(fb[4 * 4] == 14);     // src(2,3)
    assert(fb[4 * 4 + 4] == 15); // src(3,3)
    // Negative source shifts destination jointly.
    uint8_t fb2[4 * 4 * 4] = {};
    for (int i = 0; i < 16; ++i) fb2[i * 4] = (uint8_t)i;
    core_copy_rect(fb2, 4, 4, -1, 0, 0, 0, 4, 1);
    assert(fb2[4] == 0);         // fb(1,0) = src(0,0)
    assert(fb2[8] == 1);
}

void test_dirty_negative_coords() {
    // Rect hanging off the left/top edge: only the on-screen part
    // counts. Regression: cw used to be min(w, fb_w-cx), so a rect
    // at (-32,-32,64,64) dirtied 64x64 instead of 32x32, and a
    // fully off-screen rect dirtied the corner.
    CoreDirty d{};
    core_dirty_reset(&d);
    core_dirty_add(&d, 128, 128, -32, -32, 64, 64);
    assert(d.valid && d.x0 == 0 && d.y0 == 0 && d.x1 == 32 && d.y1 == 32);
    CoreDirty off{};
    core_dirty_reset(&off);
    core_dirty_add(&off, 128, 128, -100, 0, 50, 50);
    assert(!off.valid);
    core_dirty_add(nullptr, 128, 128, 0, 0, 10, 10);  // no crash
    core_dirty_reset(nullptr);

    Mask m(128, 128);
    m.dirty(-32, -32, 64, 64);  // only tile (0,0)
    assert(m.tiles() == 1);
    Mask off2(128, 128);
    off2.dirty(-100, 0, 50, 50);
    assert(off2.tiles() == 0);
}

void test_ring_and_msgs() {
    assert(core_ring_create(0) == nullptr);
    assert(core_ring_pending(nullptr) == 0);
    CoreRing *r = core_ring_create(8);
    assert(r != nullptr);
    const uint8_t in1[] = "abcdefghij";  // longer than capacity
    core_ring_write(r, in1, 10);
    assert(core_ring_pending(r) == 8);
    uint8_t out[16] = {};
    assert(core_ring_drain(r, out, sizeof out) == 8);
    assert(std::memcmp(out, "cdefghij", 8) == 0);
    // Wrap: write 6, drain 4, write 6 -> oldest 4 overwritten.
    core_ring_write(r, (const uint8_t *)"123456", 6);
    assert(core_ring_drain(r, out, 4) == 4);
    core_ring_write(r, (const uint8_t *)"ABCDEF", 6);
    assert(core_ring_pending(r) == 8);
    assert(core_ring_drain(r, out, sizeof out) == 8);
    assert(std::memcmp(out, "56ABCDEF", 8) == 0);
    core_ring_destroy(r);
    core_ring_destroy(nullptr);

    uint8_t msg[32] = {};
    assert(core_pointer_msg(msg, 0x1234, 0x00ff, 1) == 6);
    assert(msg[0] == 5 && msg[1] == 1 && msg[2] == 0x12 && msg[3] == 0x34);
    assert(msg[4] == 0x00 && msg[5] == 0xff);
    assert(core_pointer_msg(nullptr, 0, 0, 0) == 0);
    const uint32_t ks[] = {0x61, 0xff0d};
    assert(core_type_msgs(msg, ks, 2) == 32);
    assert(msg[0] == 4 && msg[1] == 1 && msg[7] == 0x61);
    assert(msg[8] == 4 && msg[9] == 0);  // key-up pair
    assert(core_type_msgs(msg, ks, 0) == 0);
    assert(core_type_msgs(nullptr, ks, 2) == 0);
}

void test_copy_rect_overlap() {
    // Overlapping move down: must copy bottom-up or rows smear.
    uint8_t fb[2 * 4 * 4] = {};
    for (int i = 0; i < 8; ++i) fb[i * 4] = (uint8_t)i;
    core_copy_rect(fb, 2, 4, 0, 0, 0, 1, 2, 3);
    assert(fb[0] == 0 && fb[4] == 1);          // row 0 untouched
    assert(fb[8] == 0 && fb[12] == 1);         // row 1 = old row 0
    assert(fb[16] == 2 && fb[20] == 3);        // row 2 = old row 1
    assert(fb[24] == 4 && fb[28] == 5);        // row 3 = old row 2
    // Full-width contiguous path: scroll up by one row.
    uint8_t fb3[2 * 4 * 4] = {};
    for (int i = 0; i < 8; ++i) fb3[i * 4] = (uint8_t)i;
    core_copy_rect(fb3, 2, 4, 0, 1, 0, 0, 2, 3);
    assert(fb3[0] == 2 && fb3[8] == 4 && fb3[16] == 6);
    assert(fb3[24] == 6);  // last row keeps its old content
}

void test_audio_ring() {
    assert(core_audio_create(0, 100) == nullptr);
    assert(core_audio_render(nullptr, nullptr, nullptr, 0) == 0);
    // Target 480 frames (10 ms at 48 kHz): silence until primed.
    CoreAudioRing *r = core_audio_create(16384, 480);
    assert(r != nullptr);
    std::vector<int16_t> in(480 * 2);
    for (int i = 0; i < 480; ++i) {
        in[i * 2] = 16384;       // left = +0.5
        in[i * 2 + 1] = -16384;  // right = -0.5
    }
    float left[512], right[512];
    assert(core_audio_write(r, in.data(), 240) == 240);
    assert(core_audio_render(r, left, right, 128) == 0);  // priming
    assert(left[0] == 0.0f && right[0] == 0.0f);
    assert(core_audio_write(r, in.data(), 240) == 240);
    assert(core_audio_fill(r) == 480);
    assert(core_audio_render(r, left, right, 128) == 128);
    assert(left[0] == 0.5f && right[0] == -0.5f);
    assert(left[127] == 0.5f && right[127] == -0.5f);
    // Drain the rest, then underrun: target grows by 240.
    assert(core_audio_render(r, left, right, 352) == 352);
    assert(core_audio_render(r, left, right, 128) == 0);
    assert(core_audio_underruns(r) == 1);
    assert(core_audio_target(r) == 720);
    // Decay holds while underruns are fresh, then lowers.
    core_audio_decay(r, 240, 480);
    assert(core_audio_target(r) == 720);
    core_audio_decay(r, 240, 480);
    assert(core_audio_target(r) == 480);
    // Resync: fill far above target skips stale audio.
    std::vector<int16_t> big(4800 * 2, 8192);
    assert(core_audio_write(r, big.data(), 4800) == 4800);
    assert(core_audio_render(r, left, right, 128) == 128);
    assert(core_audio_fill(r) == 480 + 480 - 128);
    assert(core_audio_dropped(r) > 0);
    // Wrap + capacity drop: never blocks, counts excess.
    std::vector<int16_t> huge(20000 * 2, 0);
    size_t accepted = core_audio_write(r, huge.data(), 20000);
    assert(accepted <= 16384);
    core_audio_destroy(r);
    core_audio_destroy(nullptr);
}

void test_pacer() {
    const uint64_t MS = 1'000'000;
    CorePacer p = core_pacer_make();
    // No samples: immediate request (old behaviour).
    assert(core_pacer_delay_ns(&p, 0, 0, 33 * MS) == 0);
    assert(core_pacer_delay_ns(nullptr, 0, 0, 33 * MS) == 0);
    core_pacer_observe(nullptr, 5 * MS, 0);  // NULL-safe
    // Guest at 60 FPS (gap ~17 ms), cap 30 (33 ms), transfer
    // 4 ms: published at t=100, request waits until
    // slot(133) - transfer(4) = 129, i.e. 29 ms.
    core_pacer_observe(&p, 4 * MS, 83 * MS);
    core_pacer_observe(&p, 4 * MS, 100 * MS);
    assert(core_pacer_delay_ns(&p, 100 * MS, 100 * MS, 33 * MS)
           == 29 * MS);
    // Already at/past request time: no delay.
    assert(core_pacer_delay_ns(&p, 129 * MS, 100 * MS, 33 * MS) == 0);
    assert(core_pacer_delay_ns(&p, 200 * MS, 100 * MS, 33 * MS) == 0);
    // Uncapped: never delay.
    assert(core_pacer_delay_ns(&p, 100 * MS, 100 * MS, 0) == 0);
    // Latency guard: guest rate ~= cap (gap 33 ms, cap 33 ms)
    // must NOT pace — delaying could only add input latency.
    CorePacer same = core_pacer_make();
    core_pacer_observe(&same, 4 * MS, 67 * MS);
    core_pacer_observe(&same, 4 * MS, 100 * MS);
    assert(core_pacer_delay_ns(&same, 100 * MS, 100 * MS, 33 * MS)
           == 0);
    // Quiet desktop (gap 500 ms clamped to 200): no pacing.
    CorePacer quiet = core_pacer_make();
    core_pacer_observe(&quiet, 4 * MS, 0);
    core_pacer_observe(&quiet, 4 * MS, 500 * MS);
    assert(core_pacer_delay_ns(&quiet, 500 * MS, 500 * MS, 33 * MS)
           == 0);
    // Transfer fills the interval (guest slower than cap): 0.
    CorePacer slow = core_pacer_make();
    core_pacer_observe(&slow, 40 * MS, 83 * MS);
    core_pacer_observe(&slow, 40 * MS, 100 * MS);
    assert(core_pacer_delay_ns(&slow, 100 * MS, 100 * MS, 33 * MS)
           == 0);
    // Idle 5 FPS cap with a fast guest: delay hard-capped at
    // 40 ms, so wake-up latency never grows by the interval.
    assert(core_pacer_delay_ns(&p, 100 * MS, 100 * MS, 200 * MS)
           == 40 * MS);
    // EMA alpha 1/4 and 50 ms sample clamp: one 500 ms stall
    // moves a 4 ms estimate to 4 + (50-4)/4 = 15.5 ms, not 128.
    core_pacer_observe(&p, 500 * MS, 117 * MS);
    assert(p.ema_transfer_ns == 15'500'000);
    // Steady samples converge back down.
    for (int i = 0; i < 40; i++)
        core_pacer_observe(&p, 4 * MS, (134 + i * 17) * MS);
    assert(p.ema_transfer_ns >= 4 * MS
           && p.ema_transfer_ns < 5 * MS);
}

void test_input_queue() {
    assert(core_input_create(0) == nullptr);
    assert(core_input_push(nullptr, CoreInputEvent{}) == 0);
    CoreInputQueue *q = core_input_create(1024);
    assert(q && core_input_pending(q) == 0);
    uint8_t out[8192];
    int consumed = -1;
    assert(core_input_drain_msgs(q, out, sizeof out, 1024,
                                 &consumed) == 0 && consumed == 0);
    auto ptr = [](int x, int y, uint8_t b) {
        CoreInputEvent e{}; e.type = 1; e.x = x; e.y = y;
        e.buttons = b; return e;
    };
    auto key = [](uint32_t ks, bool down) {
        CoreInputEvent e{}; e.type = down ? 2 : 3;
        e.keysym = ks; return e;
    };
    // Drag coalescing: 3 moves same buttons -> 1 msg, last pos.
    // Button change and keys never coalesce; order preserved.
    core_input_push(q, ptr(10, 10, 0));
    core_input_push(q, ptr(20, 20, 0));
    core_input_push(q, ptr(30, 30, 0));
    core_input_push(q, ptr(30, 30, 1));   // press
    core_input_push(q, key(0x61, true));
    core_input_push(q, key(0x61, false));
    core_input_push(q, ptr(30, 30, 0));   // release
    assert(core_input_pending(q) == 7);
    int n = core_input_drain_msgs(q, out, sizeof out, 1024,
                                  &consumed);
    assert(consumed == 7 && core_input_pending(q) == 0);
    // 3 pointer msgs (6 B) + 2 key msgs (8 B) = 34
    assert(n == 34);
    assert(out[0] == 5 && out[1] == 0);              // move, no btn
    assert((out[2] << 8 | out[3]) == 30);            // last x wins
    assert(out[6] == 5 && out[7] == 1);              // press
    assert(out[12] == 4 && out[13] == 1);            // key down
    assert(out[20] == 4 && out[21] == 0);            // key up
    assert(out[28] == 5 && out[29] == 0);            // release
    // max_events caps consumption; rest stays queued in order.
    for (int i = 0; i < 5; i++) core_input_push(q, key(0x62, true));
    n = core_input_drain_msgs(q, out, sizeof out, 2, &consumed);
    assert(n == 16 && consumed == 2 && core_input_pending(q) == 3);
    n = core_input_drain_msgs(q, out, sizeof out, 1024, &consumed);
    assert(n == 24 && consumed == 3);
    // Small out buffer: nothing lost, pending pointer re-queued.
    core_input_push(q, ptr(1, 2, 0));
    core_input_push(q, key(0x63, true));
    n = core_input_drain_msgs(q, out, 6, 1024, &consumed);
    assert(n == 6 && consumed == 1 && core_input_pending(q) == 1);
    n = core_input_drain_msgs(q, out, sizeof out, 1024, &consumed);
    assert(n == 8 && consumed == 1 && core_input_pending(q) == 0);
    core_input_destroy(q);
    // Full ring: push fails + counted, wraparound keeps order.
    q = core_input_create(16);
    for (int i = 0; i < 16; i++)
        assert(core_input_push(q, key(0x100 + i, true)) == 1);
    assert(core_input_push(q, key(0x999, true)) == 0);
    assert(core_input_dropped(q) == 1);
    n = core_input_drain_msgs(q, out, sizeof out, 4, &consumed);
    assert(consumed == 4);
    for (int i = 0; i < 4; i++)
        assert(core_input_push(q, key(0x200 + i, true)) == 1);
    n = core_input_drain_msgs(q, out, sizeof out, 1024, &consumed);
    assert(consumed == 16 && n == 128);
    assert((out[7] | out[6] << 8) == 0x104);         // 5th original
    assert((out[127] | out[126] << 8) == 0x203);     // last wrapped
    core_input_destroy(q);
    // Two threads: 2M key events, none lost/reordered/duplicated.
    q = core_input_create(1024);
    const int total = 2000000;
    std::thread producer([&] {
        for (int i = 0; i < total; i++) {
            CoreInputEvent e{}; e.type = 2; e.keysym = (uint32_t)i;
            while (!core_input_push(q, e)) std::this_thread::yield();
        }
    });
    uint32_t expect = 0;
    std::vector<uint8_t> buf(1024 * 8);
    while (expect < (uint32_t)total) {
        int c = 0;
        int bytes = core_input_drain_msgs(
            q, buf.data(), (int)buf.size(), 1024, &c);
        assert(bytes == c * 8);
        for (int i = 0; i < c; i++) {
            const uint8_t *m = buf.data() + i * 8;
            uint32_t ks = (uint32_t)m[4] << 24 | (uint32_t)m[5] << 16
                        | (uint32_t)m[6] << 8 | m[7];
            assert(ks == expect);
            expect++;
        }
        if (c == 0) std::this_thread::yield();
    }
    producer.join();
    assert(core_input_pending(q) == 0);
    core_input_destroy(q);
    core_input_destroy(nullptr);
}

void test_perf_counters() {
    core_perf_reset();
    std::vector<uint8_t> fb(64 * 64 * 4, 0), src(32 * 32 * 4, 7);
    core_blit(fb.data(), 64, 64, src.data(), 0, 0, 32, 32);
    core_copy_rect(fb.data(), 64, 64, 0, 0, 32, 32, 32, 32);
    CoreDirty d{}; core_dirty_reset(&d);
    core_dirty_add(&d, 64, 64, 0, 0, 10, 10);
    CorePerfStats st{}; core_perf_stats(&st);
    assert(st.blit_calls == 1 && st.blit_bytes == 32 * 32 * 4);
    assert(st.copy_rect_calls == 1 && st.copy_rect_bytes == 32 * 32 * 4);
    assert(st.dirty_add_calls == 1);
    core_perf_stats(nullptr);  // must not crash
    core_perf_reset();
    core_perf_stats(&st);
    assert(st.blit_calls == 0 && st.dirty_add_calls == 0);
}

// Micro-benchmarks (Grok guide 5/7): run with --bench, prints
// ns/op so regressions in blit/dirty/audio are visible. Not part
// of the pass/fail suite; host numbers are relative only.
int bench() {
    using clk = std::chrono::steady_clock;
    auto run = [](const char *name, int iters, auto &&fn) {
        fn();  // warmup
        auto t0 = clk::now();
        for (int i = 0; i < iters; ++i) fn();
        auto t1 = clk::now();
        double ns = std::chrono::duration<double, std::nano>(t1 - t0).count() / iters;
        std::printf("bench %-22s %8.0f ns/op\n", name, ns);
    };
    std::vector<uint8_t> fb(1280 * 720 * 4), src(1280 * 720 * 4, 3);
    run("blit full 720p", 200, [&] { core_blit(fb.data(), 1280, 720, src.data(), 0, 0, 1280, 720); });
    run("blit 320x240", 2000, [&] { core_blit(fb.data(), 1280, 720, src.data(), 100, 100, 320, 240); });
    run("copy_rect scroll", 200, [&] { core_copy_rect(fb.data(), 1280, 720, 0, 16, 0, 0, 1280, 704); });
    Mask m(1280, 720); m.dirty(0, 0, 1280, 720);
    CoreRect out[256];
    run("dirty_runs full", 20000, [&] { volatile int n = m.runs(out, 256); (void)n; });
    CoreAudioRing *r = core_audio_create(8192, 480);
    std::vector<int16_t> in(512 * 2, 1000);
    std::vector<float> l(512), rr(512);
    core_audio_write(r, in.data(), 512);
    run("audio_render 512", 20000, [&] {
        core_audio_write(r, in.data(), 512);
        volatile size_t n = core_audio_render(r, l.data(), rr.data(), 512);
        (void)n;
    });
    core_audio_destroy(r);
    run("crc32c 64KiB", 2000, [&] { volatile uint32_t c = core_crc32c(src.data(), 65536, 0xFFFFFFFFu); (void)c; });
    return 0;
}

}  // namespace

int main(int argc, char **argv) {
    if (argc > 1 && std::strcmp(argv[1], "--bench") == 0) return bench();
    test_empty();
    test_single_tile();
    test_horizontal_and_vertical_merge();
    test_full_screen_one_rect();
    test_edge_clipping();
    test_diagonal_savings();
    test_plan_choices();
    test_cap_overflow();
    test_crc_and_fps_still_work();
    test_blit_clipping();
    test_copy_rect_clipping();
    test_dirty_negative_coords();
    test_ring_and_msgs();
    test_copy_rect_overlap();
    test_audio_ring();
    test_pacer();
    test_input_queue();
    test_perf_counters();
    std::printf("core_tests: all passed\n");
    return 0;
}
