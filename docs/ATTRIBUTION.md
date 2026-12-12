# Attribution and licenses

This app is a thin iOS shell around existing open-source components.
Nothing here is relicensed; each component keeps its own license.

## Engine

- **QEMU** — GPLv2 (some parts LGPLv2.1+). We use the **utmapp/qemu**
  fork, which adds the iOS patches (TCG JIT under W^X via MAP_JIT /
  pthread_jit_write_protect_np, libucontext coroutines, shared-library
  build). Source: https://github.com/utmapp/qemu
  Pinned release tarball used by UTM v5.0.9:
  https://github.com/utmapp/qemu/releases/download/v10.0.12-utm/qemu-10.0.12-utm.tar.xz
- **UTM** (build scripts `scripts/build_dependencies.sh`, patches,
  dependency version pins in `patches/sources`) — Apache-2.0.
  Source: https://github.com/utmapp/UTM (pinned tag v5.0.9).
  Plan B additionally extracts prebuilt frameworks from the official
  UTM SE v5.0.9-2 IPA release asset; those binaries are UTM's build
  of the same sources above.

## Guest system

- **Alpine Linux** (aarch64) — the distribution is an aggregate of
  packages under their own licenses (mostly MIT/BSD/GPL); the Linux
  kernel is GPLv2. Downloaded at first launch from
  https://dl-cdn.alpinelinux.org — not redistributed inside the IPA.

## Linked frameworks

Plan A (built from source, minimal, dual-engine):
qemu-aarch64-softmmu (JIT, platform `ios`) and
qemu-tci-aarch64-softmmu (threaded TCI interpreter, platform
`ios-tci`, renamed framework, dlopen'ed for no-JIT launches) —
both are the same utmapp/qemu sources above under the same
GPLv2/LGPL terms, differing only in build flags. Their shared
dependency closure — pixman, libjpeg-turbo, libpng,
glib/gio/gobject/gmodule, gettext (intl), libiconv, libffi,
zstd, libslirp — is bundled once.

Plan B (extracted from UTM SE) additionally includes: epoxy,
spice-server, virglrenderer, vulkan loader, openssl (ssl/crypto),
opus, gstreamer/gstbase/gstapp.

Licenses of the individual libraries above: see each upstream project
(mostly LGPL/MIT/BSD/zlib-style). We do not reproduce their license
texts here; the pinned versions and source URLs are in UTM's
`patches/sources` file, which our build script clones at tag v5.0.9.
Where a license is not stated in this file, treat it as "see upstream"
rather than assuming.

## GPU stack (experimental engine=gpu build only)

- **virglrenderer** — MIT. Host renderer for VirGL/Venus.
  https://gitlab.freedesktop.org/virgl/virglrenderer
- **libepoxy** — MIT. OpenGL dispatch used by virglrenderer/QEMU.
- **ANGLE** — BSD-3-Clause. OpenGL ES over Metal/Vulkan.
  https://github.com/google/angle
- **MoltenVK** — Apache-2.0. Vulkan portability subset over Metal.
  https://github.com/KhronosGroup/MoltenVK
- **Vulkan loader/headers** — Apache-2.0 / MIT-style, see upstream.
- **Mesa** (guest drivers virgl/Venus/Zink/llvmpipe) — MIT and
  other permissive licenses, installed in the guest via apk,
  not redistributed in the IPA.

## This app's own code

The SwiftUI shell, VNC client, and build scripts in this repository
are original to this project.
