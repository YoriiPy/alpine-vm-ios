// QEMU engine entry points, provided by qemu-aarch64-softmmu.framework
// (built from utmapp/qemu or extracted from UTM SE at build time, see
// scripts/build-engine.sh and scripts/fetch-engine.sh).
// Only the ARM64 guest engine is bundled — that is the main size
// optimisation versus UTM SE, which ships seven guest architectures.
//
// Signature verified against UTM's UTMQemuSystem.m (v5.0.9):
//   int (*_qemu_init)(int, const char *[], const char *[]);
// The third argument is envp. Declaring the two-argument form would
// pass garbage as envp and crash inside QEMU.
// qemu_system_shutdown_request is NOT exported by the framework
// (not in qemu.symbols), so shutdown/pause go through QMP instead.
// Declared without const so Swift can pass its mutable C string
// arrays directly; the real signature is const-qualified, which is
// ABI-identical.
#ifdef __cplusplus
extern "C" {
#endif
int qemu_init(int argc, char *argv[], char *envp[]);
void qemu_main_loop(void);
void qemu_cleanup(void);
#ifdef __cplusplus
}
#endif

// Low-level C++/NEON core (LinovaVM/Core): hot paths. Relative
// include so the header resolves without HEADER_SEARCH_PATHS.
#include "../Core/core.h"
