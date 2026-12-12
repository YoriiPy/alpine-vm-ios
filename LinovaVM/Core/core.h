// LinovaVM low-level core: the hot paths, in C++17 + NEON.
//
// Swift owns UI and control. Everything that runs per-pixel,
// per-rect or per-input-event lives here, where there is no ARC,
// no array bounds-checking ceremony, no closure capture and no
// allocator in the loop. One C ABI surface, called from Swift
// through the bridging header.
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- Framebuffer blit / CopyRect -------------------------------------
// BGRA32, row stride = fb_w * 4. Coordinates are clipped inside;
// callers pass raw RFB rect values. NEON wide copies on arm64,
// memcpy fallback elsewhere (host tests).

// Copy a Raw rect (src is w*h*4 tightly packed) into the framebuffer.
void core_blit(uint8_t *fb, int fb_w, int fb_h,
               const uint8_t *src, int x, int y, int w, int h);

// CopyRect: move a region inside the framebuffer, overlap-safe.
void core_copy_rect(uint8_t *fb, int fb_w, int fb_h,
                    int sx, int sy, int dx, int dy, int w, int h);

// ---- Dirty-rect union -------------------------------------------------
// One union rect, updated per rect, consumed per texture upload.
// Stored as x0,y0,x1,y1 (exclusive) in a caller-owned struct so
// there is no allocation and no Swift tuple traffic per rect.
typedef struct {
    int32_t x0, y0, x1, y1;
    int32_t valid;
} CoreDirty;

void core_dirty_reset(CoreDirty *d);
// Union (x,y,w,h) clipped to fb_w x fb_h into *d.
void core_dirty_add(CoreDirty *d, int fb_w, int fb_h,
                    int x, int y, int w, int h);

// ---- RFB input message builders ---------------------------------------
// Build one message into a caller buffer, return byte count.
// Batching keyboard text into ONE write instead of 2*N writes is
// the win; the builders themselves are branch-light byte stores.

// NULL out (or NULL keysyms / count <= 0) returns 0, writes nothing.
int core_pointer_msg(uint8_t *out, int x, int y, uint8_t buttons);
int core_key_msg(uint8_t *out, uint32_t keysym, int down);
// Down+up pair per keysym, all keysyms in one buffer.
// out must hold count * 16 bytes. Returns bytes written.
int core_type_msgs(uint8_t *out, const uint32_t *keysyms, int count);

// ---- FPS meter ---------------------------------------------------------
// Ring of the last 128 publish timestamps (nanoseconds, monotonic).
// No Date objects, no array filtering per frame: push is O(1),
// fps() walks back at most 128 entries.
typedef struct {
    uint64_t ts[128];
    int32_t head;
    int32_t count;
} CoreFPS;

CoreFPS core_fps_make(void);
void core_fps_push(CoreFPS *f, uint64_t now_ns);
double core_fps_value(const CoreFPS *f, uint64_t now_ns);

// ---- Serial/console ring buffer ---------------------------------------
// Fixed-capacity byte ring for guest serial output: append is a
// memcpy (two at wrap), never an allocation, never a String
// concatenation. Drain copies out the pending bytes for the UI.
typedef struct CoreRing CoreRing;
// capacity 0 returns NULL; all ring calls tolerate NULL.
CoreRing *core_ring_create(size_t capacity);
void core_ring_destroy(CoreRing *r);
void core_ring_write(CoreRing *r, const uint8_t *data, size_t len);
// Copy up to cap pending bytes into out, return bytes copied.
size_t core_ring_drain(CoreRing *r, uint8_t *out, size_t cap);
size_t core_ring_pending(const CoreRing *r);

// Monotonic nanoseconds, for pacing/FPS without Date allocation.
uint64_t core_now_ns(void);

// CRC32C via ARM crc32 instructions (asm): snapshot/capsule hashes.
// Raw CRC register: pass 0xFFFFFFFF in and XOR the result with
// 0xFFFFFFFF for the standard CRC32C check value; chain by feeding
// the previous raw result back in. NULL data returns crc unchanged.
uint32_t core_crc32c(const uint8_t *data, size_t len, uint32_t crc);
// Dirty-tile population via NEON cnt: partial vs full upload choice.
int core_popcount64(uint64_t mask);
// Mark 64x64 dirty tiles in a caller bitmask; returns newly set.
int core_dirty_tiles(uint64_t *mask, int tiles_x, int fb_w, int fb_h,
                     int x, int y, int w, int h);

// ---- Dirty-tile upload plan -------------------------------------------
// The union rect wastes bytes when changes are diagonal (cursor in
// one corner, clock in the other: union = whole frame). Tiles waste
// texture.replace calls when the whole screen changes. So: merge
// dirty tiles into rectangles (horizontal runs, then vertical merge
// of identical runs in adjacent rows) and pick union vs tiles vs
// full by byte cost, charging each extra replace call a fixed
// pixel-equivalent overhead. All in the core: no Swift allocation
// or tuple traffic per frame, host-testable.
typedef struct {
    int32_t x, y, w, h;
} CoreRect;

// Merge the tile mask into at most out_cap rectangles (clipped to
// fb_w x fb_h). Returns rectangle count, or -1 if out_cap is too
// small (caller falls back to the union rect).
int core_dirty_runs(const uint64_t *mask, int tiles_x, int tiles_y,
                    int fb_w, int fb_h, CoreRect *out, int out_cap);
// Total set tiles in a mask of `words` uint64 words.
int core_dirty_tile_count(const uint64_t *mask, int words);
// Upload plan: 0 = nothing, 1 = union rect, 2 = tile rects,
// 3 = full frame. Areas in pixels; runs = rectangle count.
int core_choose_upload(int64_t union_px, int64_t tile_px, int runs,
                       int64_t full_px);

// ---- Guest audio: lock-free SPSC ring + adaptive jitter buffer ------
// One writer (FIFO reader thread, interleaved s16 stereo frames),
// one reader (AVAudioSourceNode render callback, deinterleaved
// float32). No locks, no allocation, no Objective-C in the render
// path: head/tail are atomics with acquire/release pairing, the
// s16->float conversion is NEON (vld2/vcvt) on arm64.
//
// Jitter policy lives here so the render callback stays trivial:
// playback primes only once `target` frames are buffered (the
// latency floor), an underrun re-primes and raises the target by
// 5 ms (cap 80 ms at 48 kHz), and a fill far above target (host
// stall, stdio burst) resyncs by skipping the excess instead of
// letting delay accumulate. core_audio_decay() lowers the target
// back toward the floor after a stable stretch (called ~1/s by
// the writer thread, never from render).
typedef struct CoreAudioRing CoreAudioRing;
// capacity_frames is rounded up to a power of two; 0 returns NULL.
CoreAudioRing *core_audio_create(size_t capacity_frames,
                                 size_t target_frames);
void core_audio_destroy(CoreAudioRing *r);
// Writer side: push interleaved s16 stereo frames. Returns frames
// accepted; excess over capacity is dropped (counted), never
// blocks. NULL-safe.
size_t core_audio_write(CoreAudioRing *r, const int16_t *frames,
                        size_t frame_count);
// Render side: fill left/right with frame_count float samples
// (silence while priming/underrun). Returns frames of real audio.
size_t core_audio_render(CoreAudioRing *r, float *left, float *right,
                         size_t frame_count);
size_t core_audio_fill(const CoreAudioRing *r);
size_t core_audio_target(const CoreAudioRing *r);
uint64_t core_audio_underruns(const CoreAudioRing *r);
uint64_t core_audio_dropped(const CoreAudioRing *r);
// Lower target by step_frames toward floor_frames if no underrun
// happened since the last call. Writer thread only.
void core_audio_decay(CoreAudioRing *r, size_t step_frames,
                      size_t floor_frames);

// ---- Predictive frame pacing ------------------------------------------
// When the guest renders faster than the presentation cap (30 FPS
// cap, 60 FPS guest), requesting the next incremental update the
// instant a frame lands makes QEMU encode and us blit frames that
// publish-coalescing then throws away: wasted CPU on both sides,
// and the frame that does get shown is the oldest of the burst.
// Instead, delay the request so the next frame *arrives* at the
// next publish slot: request_time = last_publish + interval -
// transfer_estimate. The estimate is an EMA (alpha 1/4) of the
// measured receive+blit time of past frames (header byte to last
// rect; idle waiting for the guest to dirty something is NOT in
// the sample, so a quiet desktop does not inflate it).
// Safety rails, all returning delay 0 (= request immediately, the
// old behaviour): no samples yet, transfer already fills the
// interval (guest slower than cap), slot already reached. The
// delay is hard-capped at 40 ms so a 5 FPS idle cap can never
// add more than that to input latency on wake.
typedef struct {
    uint64_t ema_transfer_ns;
    uint64_t ema_gap_ns;       // inter-arrival EMA: guest rate
    uint64_t last_arrival_ns;
    int32_t samples;
} CorePacer;

CorePacer core_pacer_make(void);
// Feed one frame's receive+blit duration and its arrival time.
// Transfer samples are clamped to 50 ms: a scheduler stall is
// not transfer time and must not poison the estimate. The
// inter-arrival gap EMA is the latency guard: pacing only
// engages while the guest demonstrably outruns the cap
// (gap < 80% of interval). At guest rate ~= cap, or on a quiet
// desktop, delaying the request could only add input latency,
// so the pacer stays out of the way.
void core_pacer_observe(CorePacer *p, uint64_t transfer_ns,
                        uint64_t arrival_ns);
// Nanoseconds to wait before sending the next incremental-update
// request, given now, the last publish time and the cap interval
// (all monotonic ns; interval 0 = uncapped, always 0).
uint64_t core_pacer_delay_ns(const CorePacer *p, uint64_t now_ns,
                             uint64_t last_publish_ns,
                             uint64_t interval_ns);

// ---- Lock-free input queue (SPSC) --------------------------------------
// One producer (UI thread: touches, keyboard, gamepad skins), one
// consumer (the VNC send queue, sole socket writer for input).
// Replaces the NSLock + 4 ms DispatchWorkItem pointer coalescing:
// the UI thread never waits on the socket path, and coalescing
// moves to the consumer, which collapses everything queued into
// ONE write. A single ordered channel also guarantees press/
// release order across keys+pointer, which two separate locks
// never did. Honest scope: input is tens of events/s, this is
// about never blocking UI and about ordering, not throughput.
//
// Overflow policy is the caller's: push returns 0 when full.
// Pointer moves may drop (the next move replaces them); key and
// button-change events must not — the caller falls back to a
// direct send rather than risk a stuck key in the guest.
typedef struct {
    uint8_t type;      // 1 = pointer, 2 = key down, 3 = key up
    uint8_t buttons;   // pointer only
    uint16_t reserved;
    int32_t x, y;      // pointer only
    uint32_t keysym;   // key only
} CoreInputEvent;      // 16 bytes, no timestamp: order is the queue

typedef struct CoreInputQueue CoreInputQueue;
// capacity rounded up to a power of two (min 16); 0 returns NULL.
CoreInputQueue *core_input_create(size_t capacity);
void core_input_destroy(CoreInputQueue *q);
// Producer thread only. Returns 1 queued, 0 full (counted as
// dropped) or NULL queue. Never blocks, never allocates.
int core_input_push(CoreInputQueue *q, CoreInputEvent ev);
// Consumer thread only. Drain up to max_events into RFB messages
// in out (needs max_events * 8 bytes), coalescing consecutive
// pointer events with unchanged buttons to the last position —
// button changes and keys are never coalesced away. Returns
// bytes written; *events_out (if non-NULL) gets events consumed,
// which is >= messages written. Stops early only if out is full.
int core_input_drain_msgs(CoreInputQueue *q, uint8_t *out,
                          int out_cap, int max_events,
                          int *events_out);
size_t core_input_pending(const CoreInputQueue *q);
uint64_t core_input_dropped(const CoreInputQueue *q);

// ---- Perf counters (Grok low-level guide: measure first) -------------
// Per-call (never per-row/per-sample) relaxed atomic counters so the
// hot paths can be profiled on device without Instruments: blit /
// CopyRect volume, audio render volume, dirty-rect traffic. Swift
// can poll core_perf_stats() ~1/s for the diagnostics screen; the
// increments are one relaxed fetch_add per call, not per pixel.
typedef struct {
    uint64_t blit_calls, blit_bytes;
    uint64_t copy_rect_calls, copy_rect_bytes;
    uint64_t audio_render_calls, audio_frames;
    uint64_t dirty_add_calls;
} CorePerfStats;
void core_perf_stats(CorePerfStats *out);
void core_perf_reset(void);

#ifdef __cplusplus
}
#endif
