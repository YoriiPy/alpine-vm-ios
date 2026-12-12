#!/usr/bin/env bash
# Plan A: build QEMU from source, minimal, for ONE guest: Alpine aarch64
# with a graphical display (XFCE) rendered by the app's own VNC client.
#
# We do not reinvent the iOS port. UTM maintains it: utmapp/qemu is a
# QEMU fork with the iOS patches (MAP_JIT / pthread_jit_write_protect_np
# for TCG JIT under W^X, libucontext coroutines, shared-lib build), and
# utmapp/UTM scripts/build_dependencies.sh cross-compiles it and all
# dependencies for iOS arm64. Vanilla QEMU cannot JIT on iOS.
#
# What we change vs UTM, by patching their script in a pinned clone:
#   * target-list=aarch64-softmmu only (UTM SE ships 7 guest arches)
#   * DUAL ENGINE (1.4.2): platform "ios" (TCG JIT, activates
#     with a debugger attached via AltStore/SideStore/StikDebug)
#     AND platform "ios-tci" (threaded interpreter, generates
#     no executable code, runs with no JIT at all). Both are
#     the same minimal QEMU/config/dependencies; the TCI copy
#     is renamed qemu-tci-aarch64-softmmu.framework and
#     dlopen'ed at launch only for a no-JIT start (UTM ships
#     several qemu-*-softmmu frameworks and dlopens one the
#     same way). JIT live -> JIT engine; JIT off -> TCI,
#     Linux still launches, in honest slow mode. The GPU
#     experiment stays JIT-only (no second GPU stack).
#   * graphics kept, but only what VNC needs: --enable-vnc (+jpeg),
#     virtio-gpu/ramfb are guest devices compiled into softmmu, pixman
#     for software rendering. Spice, VirGL, OpenGL, Vulkan/MoltenVK,
#     Mesa, DXMT are cut: VNC + software virtio-gpu/ramfb works without
#     epoxy/virglrenderer, just without GPU acceleration.
#   * cut: spice client/server, gstreamer, usbredir/libusb, swtpm,
#     openssl/gcrypt, opus, soup/phodav, webkit/angle, llvm, hypervisor
#     (no HVF: TCG only), docs, guest-agent, tools, capstone, plugins,
#     xen/kvm, smartcard, external audio backends (coreaudio is
#     macOS-only; guest sound uses QEMU's built-in wav audiodev
#     -> FIFO -> AVAudioEngine, see docs/AUDIO.md).
#   * kept: slirp (user networking + SSH port-forward), zstd, jpeg
#     (VNC encoding), glib stack, libucontext (coroutines). png is
#     NOT force-enabled: libpng.pc Requires zlib and the UTM sysroot
#     ships no zlib.pc (system libz), so --enable-png kills meson
#     setup; auto leaves it off as in all pre-1.5.25 builds.
#   * virtio-9p/virtfs is NOT enabled: QEMU virtfs needs a Linux host,
#     it does not build for iOS. Shared folder must go over slirp
#     (e.g. SSH/SCP) instead. This is a real limitation, not a choice.
#
# Every patch is asserted: if upstream changed and a pattern is gone,
# this script fails loudly instead of silently building the wrong thing.
set -euo pipefail

UTM_TAG="v5.0.9"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.tmp/engine-build"
FRAMEWORKS_DIR="$ROOT/Frameworks"

if [ "$(uname)" != "Darwin" ]; then
  echo "ERROR: build-engine.sh must run on macOS (Xcode + iOS SDK)." >&2
  echo "On other systems use scripts/fetch-engine.sh (plan B)." >&2
  exit 1
fi

# Homebrew keg-only tools are not linked into PATH: system bison is
# 2.3 and UTM check_env requires >= 2.4 (their CI adds the brew
# bison bin dir to PATH explicitly). Same for gettext msgfmt and
# glib-utils. Without this plan A died in check_env on every CI and
# silently fell back to the no-JIT extract engine.
if command -v brew >/dev/null 2>&1; then
  for pkg in bison gettext glib-utils llvm; do
    d="$(brew --prefix "$pkg" 2>/dev/null)/bin"
    [ -d "$d" ] && PATH="$d:$PATH"
  done
  export PATH
fi
echo "bison: $(command -v bison) $(bison -V | head -1)"
echo "msgfmt: $(command -v msgfmt || echo MISSING)"
echo "glib-mkenums: $(command -v glib-mkenums || echo MISSING)"

mkdir -p "$WORK"
cd "$WORK"

if [ ! -d UTM/.git ]; then
  echo "Cloning utmapp/UTM $UTM_TAG (shallow)..."
  git clone --depth 1 --branch "$UTM_TAG" https://github.com/utmapp/UTM.git UTM
fi
cd UTM
git checkout -- scripts/build_dependencies.sh patches

# Dual-protocol JIT region prepare. UTM's QEMU speaks legacy
# brk #0x69 (x0=addr, x1=len) and ignores the result, so with
# StikDebug's universal.js selected the region is never prepared:
# universal.js cleanly rejects 0x69 by writing sentinel
# 0xE0000069 into x0 and stepping over, QEMU proceeds, and the
# first TB execution dies inside qemu_init despite a live
# debugger + tunnel (P_TRACED/CS_DEBUGGED true on device).
# Append a hunk to the UTM qemu patch file: after brk #0x69, if x0 is the
# sentinel, fall through to the universal protocol
# (brk #0xf00d, x16=1 CMD_PREPARE_REGION, x0=addr, x1=len).
# legacy.js prepares on 0x69 and leaves x0 != sentinel, so
# both scripts now work; legacy.js remains preferred.
python3 - <<'PYEOF'
import glob, pathlib, sys
# The brk #0x69 code lives in the utmapp/qemu fork tarball
# (tcg/region.c), NOT in UTM's patches/ — the previous regex
# search over patches/qemu-*-utm.patch found 0 hits and every
# source build since d453545 died in 1s and fell back to the
# extract engine (CI runs 43-45, annotations). download() in
# build_dependencies.sh applies patches/<qemu-name>.patch to
# the unpacked tarball, so append a real hunk for
# tcg/region.c to that patch file. Verified locally against
# qemu-10.0.12-utm.tar.xz: patch -p1 applies, line 658.
hunk = """diff --git a/tcg/region.c b/tcg/region.c
--- a/tcg/region.c
+++ b/tcg/region.c
@@ -654,7 +654,7 @@ static void break_prepare_jit_region(mach_vm_address_t addr, size_t len)
 static void break_prepare_jit_region(mach_vm_address_t addr, size_t len)
 {
     asm ("mov x0, %0\\n"
          "mov x1, %1\\n"
-         "brk #0x69" :: "r" (addr), "r" (len) : "x0", "x1");
+         "brk #0x69\\n" "movz x2, #0x69\\n" "movk x2, #0xe000, lsl #16\\n" "cmp x0, x2\\n" "b.ne 1f\\n" "mov x0, %0\\n" "mov x1, %1\\n" "mov x16, #1\\n" "brk #0xf00d\\n" "1:\\n" :: "r" (addr), "r" (len) : "x0", "x1", "x2", "x16", "cc", "memory");
 }
 #endif
"""
hits = 0
for name in glob.glob("patches/qemu-*-utm.patch"):
    p = pathlib.Path(name)
    s = p.read_text()
    if "brk #0xf00d" in s:
        hits += 1
        continue
    p.write_text(s.rstrip("\n") + "\n" + hunk)
    hits += 1
    print(f"dual-protocol JIT hunk appended to {name}")
if hits != 1:
    sys.exit(f"PATCH FAILED: qemu patch files found {hits}, expected 1")
PYEOF

python3 - <<'PYEOF'
import os, pathlib, re, sys
# GPU plan (docs/GPU.md): ALPINE_GPU_ENGINE=1 keeps the virglrenderer /
# epoxy / ANGLE(webkit) / Vulkan loader / MoltenVK stack that the
# minimal build cuts, and enables QEMU OpenGL+virglrenderer.
# Default (unset) is byte-identical to the minimal software engine.
GPU = os.environ.get("ALPINE_GPU_ENGINE") == "1"

p = pathlib.Path("scripts/build_dependencies.sh")
s = p.read_text()

def sub(old, new, count=1):
    global s
    found = s.count(old)
    if found < count:
        sys.exit(f"PATCH FAILED: pattern not found ({found}x): {old[:80]!r}")
    s = s.replace(old, new, count)

# --- check_env: drop host tools only needed for GPU/spice builds ---
for line in [
    '    brew --prefix spirv-llvm-translator >/dev/null 2>&1 || { echo >&2 "${RED}You must install \'spirv-llvm-translator\' from Homebrew.${NC}"; exit 1; }\n',
    '    brew --prefix libxcb >/dev/null 2>&1 || { echo >&2 "${RED}You must install \'libxcb\' from Homebrew.${NC}"; exit 1; }\n',
    '    brew --prefix libxrandr >/dev/null 2>&1 || { echo >&2 "${RED}You must install \'libxrandr\' from Homebrew.${NC}"; exit 1; }\n',
    '    command -v gpg-error-config >/dev/null 2>&1 || { echo >&2 "${RED}You must install \'libgpg-error\' on your host machine.\\n\\t\'gpg-error-config\' needs to be in your \\$PATH as well.${NC}"; exit 1; }\n',
]:
    sub(line, "")

# --- download_all: only what the minimal build compiles ---
GPU_KEEP = {
    '    clone $WEBKIT_REPO $WEBKIT_COMMIT "$WEBKIT_SUBDIRS"\n',
    "    clone $EPOXY_REPO $EPOXY_COMMIT\n",
    "    clone $VULKAN_LOADER_REPO $VULKAN_LOADER_COMMIT\n",
    "    clone $VIRGLRENDERER_REPO $VIRGLRENDERER_COMMIT\n",
    "    clone $MOLTENVK_REPO $MOLTENVK_COMMIT\n",
    "    clone_moltenvk_dependences $MOLTENVK_REPO\n",
    "    clone $MESA_REPO $MESA_COMMIT\n",
}
for line in [
    "    download $GPG_ERROR_SRC\n",
    "    download $GCRYPT_SRC\n",
    "    download $OPENSSL_SRC\n",
    "    download $TPMS_SRC\n",
    "    download $SWTPM_SRC\n",
    "    download $OPUS_SRC\n",
    "    download $SPICE_PROTOCOL_SRC\n",
    "    download $SPICE_SERVER_SRC\n",
    "    download $JSON_GLIB_SRC\n",
    "    download $GST_SRC\n",
    "    download $GST_BASE_SRC\n",
    "    download $GST_GOOD_SRC\n",
    "    download $XML2_SRC\n",
    "    download $SOUP_SRC\n",
    "    download $PHODAV_SRC\n",
    "    download $SPICE_CLIENT_SRC\n",
    "    if [ -z \"$SKIP_USB_BUILD\" ]; then\n        download $USB_SRC\n        download $USBREDIR_SRC\n    fi\n",
    '    clone $WEBKIT_REPO $WEBKIT_COMMIT "$WEBKIT_SUBDIRS"\n',
    "    clone $EPOXY_REPO $EPOXY_COMMIT\n",
    "    clone $VULKAN_LOADER_REPO $VULKAN_LOADER_COMMIT\n",
    "    clone $VIRGLRENDERER_REPO $VIRGLRENDERER_COMMIT\n",
    "    clone $HYPERVISOR_REPO $HYPERVISOR_COMMIT\n",
    "    clone $MESA_REPO $MESA_COMMIT\n",
    "    clone $MOLTENVK_REPO $MOLTENVK_COMMIT\n",
    "    clone_moltenvk_dependences $MOLTENVK_REPO\n",
    "    download $LLVM15_SRC\n",
    "    clone $DXMT_REPO $DXMT_COMMIT\n",
    "    clone $D3DMETAL_REPO $D3DMETAL_COMMIT\n",
]:
    if GPU and line in GPU_KEEP:
        continue
    sub(line, "")

# --- build_qemu_dependencies: minimal dependency set ---
old_deps = s[s.index("build_qemu_dependencies () {"):s.index("build_spice_client () {")]
new_deps = """build_qemu_dependencies () {
    build $FFI_SRC
    build $ICONV_SRC
    gl_cv_onwards_func_strchrnul=future build $GETTEXT_SRC --disable-java
    build $PNG_SRC
    build $JPEG_TURBO_SRC
    meson_build $GLIB_SRC -Dtests=false -Ddtrace=disabled
    build $PIXMAN_SRC
    ZSTD_BASENAME="$(basename $ZSTD_SRC)"
    meson_build "$BUILD_DIR/${ZSTD_BASENAME%.tar.*}/build/meson"
    meson_darwin_build $SLIRP_SRC
    meson_build $LIBUCONTEXT_REPO -Ddefault_library=static -Dfreestanding=true
}

"""
if not GPU:
    s = s.replace(old_deps, new_deps)

# --- final build sequence: no spice client, no Vulkan/D3D drivers ---
# Remove EVERY call site (any indent), not just the first at column
# 0: a surviving call would build against sources download_all no
# longer fetches. The "name () {" definition does not match.
def sub_calls(name):
    global s
    s, n = re.subn(rf"(?m)^[ \t]*{name}[ \t]*$", ":", s)
    if n == 0:
        sys.exit(f"PATCH FAILED: no call site found for {name}")
    print(f"{name} calls neutralized: {n}")

sub_calls("build_spice_client")
if not GPU:
    sub_calls("build_vulkan_drivers")
sub_calls("build_d3d_drivers")

# --- gst tail: gstreamer is not built, remove_shared_gst_plugins
# would find(1) a missing dir and kill the set -e script at the end.
# Neutralize call sites only: the definition line
# "remove_shared_gst_plugins () {" must survive, or its body is
# orphaned and the patched script is a bash syntax error.
s, n = re.subn(r"(?m)^[ \t]*remove_shared_gst_plugins(?:[ \t]+(?!\()[^\n]*)?$",
               ":", s)
if n == 0:
    sys.exit("PATCH FAILED: no remove_shared_gst_plugins call site found")
print(f"remove_shared_gst_plugins calls neutralized: {n}")

# --- QEMU configure: one target, VNC graphics, TCG JIT, everything else off ---
sub(
    'QEMU_PLATFORM_BUILD_FLAGS="--enable-shared-lib --disable-cocoa --disable-sdl --disable-coreaudio --disable-slirp-smbd --enable-ucontext --with-coroutine=libucontext $HVF_FLAGS $TCI_BUILD_FLAGS"',
    'QEMU_PLATFORM_BUILD_FLAGS="--enable-shared-lib '
    # NOT $(case ...): macOS /bin/bash 3.2 cannot parse a case
    # pattern ")" inside $() in double quotes (CI aee9498:
    # build_dependencies.sh line 998 syntax error near newline).
    # TCI flags must match UTM's TCI_BUILD_FLAGS exactly: the
    # threaded interpreter's computed-goto handlers break under
    # linker dedup/compact-unwind, hence -no_deduplicate,
    # -random_uuid, -no_compact_unwind. 1.4.2 dropped them and
    # the TCI twin crashed in qemu_init with no debugger.
    '$(if [ "${PLATFORM%-tci}" != "$PLATFORM" ]; then echo --enable-tcg-threaded-interpreter --extra-cflags=-Wno-unused-command-line-argument --extra-ldflags=-Wl,-no_deduplicate --extra-ldflags=-Wl,-random_uuid --extra-ldflags=-Wl,-no_compact_unwind; fi) '
    '--target-list=aarch64-softmmu '
    '--enable-vnc --enable-vnc-jpeg --enable-slirp --disable-slirp-smbd '
    '--enable-ucontext --with-coroutine=libucontext '
    '--disable-spice ' + ('--enable-virglrenderer --enable-opengl ' if GPU else '--disable-virglrenderer --disable-opengl ') + '--disable-gtk '
    '--disable-sdl --disable-cocoa --disable-curses --disable-vte '
    '--disable-docs --disable-guest-agent --disable-tools --disable-capstone '
    '--disable-plugins --disable-xen --disable-kvm --disable-hvf '
    '--disable-tpm --disable-usb-redir --disable-smartcard '
    '--disable-alsa --disable-pa --disable-oss --disable-jack --disable-coreaudio '
    '--disable-gnutls --disable-nettle --disable-gcrypt --disable-attr '
    '--disable-curl --disable-libnfs --disable-libssh --disable-rdma '
    '--disable-vhost-user --disable-vhost-kernel --disable-linux-aio '
    '--enable-tcg --enable-pixman --enable-zstd --enable-fdt=internal '
    '--disable-libusb --disable-gio --disable-dbus-display '
    '--disable-vmnet --disable-pvg --disable-hv-balloon --disable-replication '
    '--disable-colo-proxy --disable-spice-protocol --disable-vnc-sasl '
    '--disable-auth-pam --disable-sndio --disable-pipewire --disable-dsound '
    '--disable-modules --disable-rust --disable-bochs --disable-cloop '
    '--disable-dmg --disable-parallels --disable-qcow1 --disable-qed '
    '--disable-vdi --disable-vhdx --disable-vmdk --disable-vpc '
    '--disable-bzip2 --disable-lzfse '
    '--disable-linux-io-uring --disable-seccomp --disable-debug-tcg '
    '--enable-strip"',
)

p.write_text(s)
print("build_dependencies.sh patched OK")
PYEOF

echo "Building minimal QEMU + dependencies for iOS arm64 (this is the slow part)..."
./scripts/build_dependencies.sh -p ios -a arm64

SYSROOT="$(pwd)/sysroot-iOS-arm64"
if [ ! -d "$SYSROOT/Frameworks/qemu-aarch64-softmmu.framework" ]; then
  echo "ERROR: qemu-aarch64-softmmu.framework not produced. Contents:" >&2
  ls "$SYSROOT/Frameworks" >&2 || true
  exit 1
fi

echo "Verifying @rpath dependencies of the built engine..."
otool -L "$SYSROOT/Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu"

mkdir -p "$FRAMEWORKS_DIR"
find "$FRAMEWORKS_DIR" -maxdepth 1 -name '*.framework' -exec rm -rf {} +
# Copy the transitive @rpath closure, nothing else.
python3 - "$SYSROOT" "$FRAMEWORKS_DIR" <<'PYEOF'
import pathlib, re, shutil, subprocess, sys

sysroot, dest = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
src_dir = sysroot / "Frameworks"

def rpath_deps(binary):
    out = subprocess.run(["otool", "-L", str(binary)],
                         capture_output=True, text=True, check=True).stdout
    deps = []
    for line in out.splitlines()[1:]:
        m = re.search(r"@rpath/([^/]+)\.framework/", line)
        if m:
            deps.append(m.group(1))
    return deps

seen, stack = set(), ["qemu-aarch64-softmmu"]
while stack:
    fw = stack.pop()
    if fw in seen:
        continue
    seen.add(fw)
    binary = src_dir / f"{fw}.framework" / fw
    if not binary.exists():
        sys.exit(f"ERROR: dependency {fw}.framework missing from sysroot")
    stack.extend(d for d in rpath_deps(binary) if d not in seen)

for fw in sorted(seen):
    shutil.copytree(src_dir / f"{fw}.framework", dest / f"{fw}.framework")
    sig = dest / f"{fw}.framework" / "_CodeSignature"
    if sig.exists():
        shutil.rmtree(sig)
print("Copied frameworks:", ", ".join(sorted(seen)))
PYEOF

# Strip local symbols and drop headers/module maps from the shipped
# frameworks: the app links via the bridging header, headers inside
# the IPA are dead weight. strip -x keeps exported symbols (qemu_init
# etc.) intact.
for fw in "$FRAMEWORKS_DIR"/*.framework; do
  name="$(basename "$fw" .framework)"
  [ -f "$fw/$name" ] && strip -x "$fw/$name" || true
  rm -rf "$fw/Headers" "$fw/Modules" "$fw/PrivateHeaders"
done

# --- Dual engine: TCI twin for no-JIT launches ---
# Same patched UTM tree, platform ios-tci. Seed its build dir
# with the already-downloaded tarballs/clones from the JIT
# build so download_all does not hit the network twice;
# dependencies rebuild into sysroot-iOS-TCI-arm64 (same pins,
# same minimal set), but only the QEMU framework itself is
# shipped from there — the dependency closure is shared with
# the JIT engine, exactly one copy of glib/pixman/slirp/…
# TCI twin failure is fatal: dual is required (workflow
# stamp refuses JIT-only), and a JIT-only success here
# poisons the engine cache under this script's hash.
if [ "${ALPINE_GPU_ENGINE:-0}" != "1" ]; then
( set -e
  echo "Building TCI twin engine (ios-tci, interpreter, no JIT)..."
  mkdir -p build-iOS-TCI-arm64
  for f in build-iOS-arm64/*.tar.*; do
    [ -f "$f" ] && cp -n "$f" build-iOS-TCI-arm64/ || true
  done
  for d in build-iOS-arm64/*.git; do
    [ -d "$d" ] && [ ! -d "build-iOS-TCI-arm64/$(basename "$d")" ] \
      && cp -R "$d" build-iOS-TCI-arm64/ || true
  done
  ./scripts/build_dependencies.sh -p ios-tci -a arm64
  TCI_SYSROOT="$(pwd)/sysroot-iOS-TCI-arm64"
  TCI_SRC="$TCI_SYSROOT/Frameworks/qemu-aarch64-softmmu.framework"
  if [ ! -f "$TCI_SRC/qemu-aarch64-softmmu" ]; then
    echo "ERROR: TCI qemu-aarch64-softmmu.framework not produced. Contents:" >&2
    ls "$TCI_SYSROOT/Frameworks" >&2 || true
    exit 1
  fi
  TCI_DST="$FRAMEWORKS_DIR/qemu-tci-aarch64-softmmu.framework"
  rm -rf "$TCI_DST"
  cp -R "$TCI_SRC" "$TCI_DST"
  mv "$TCI_DST/qemu-aarch64-softmmu" "$TCI_DST/qemu-tci-aarch64-softmmu"
  rm -rf "$TCI_DST/_CodeSignature" "$TCI_DST/Headers" \
         "$TCI_DST/Modules" "$TCI_DST/PrivateHeaders"
  # New install name so dyld treats it as a distinct library
  # from the linked JIT engine (same exported qemu_* symbols,
  # resolved by dlopen RTLD_LOCAL|RTLD_FIRST + dlsym).
  install_name_tool -id \
    "@rpath/qemu-tci-aarch64-softmmu.framework/qemu-tci-aarch64-softmmu" \
    "$TCI_DST/qemu-tci-aarch64-softmmu"
  # LiveContainer: @executable_path is the HOST app, so the
  # twin's @rpath deps (glib/pixman/slirp) must also resolve
  # relative to the twin itself (@loader_path/.. =
  # guest Frameworks/). Without this dlopen fails or picks
  # a host copy in LC while SideStore works.
  install_name_tool -add_rpath "@loader_path/.." \
    "$TCI_DST/qemu-tci-aarch64-softmmu" 2>/dev/null || true
  if [ -f "$TCI_DST/Info.plist" ]; then
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleExecutable qemu-tci-aarch64-softmmu" \
      "$TCI_DST/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleIdentifier com.gasan.alpinevm.qemu-tci-aarch64-softmmu" \
      "$TCI_DST/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy \
      -c "Set :CFBundleName qemu-tci-aarch64-softmmu" \
      "$TCI_DST/Info.plist" 2>/dev/null || true
  fi
  strip -x "$TCI_DST/qemu-tci-aarch64-softmmu" || true
  # The twin must export the three entry points the app
  # dlsyms (RTLD_NOW at runtime: a missing one is a clean
  # error there, but catch it here where it is fixable).
  TCI_EXPORTS="$(nm -gU "$TCI_DST/qemu-tci-aarch64-softmmu")"
  for sym in qemu_init qemu_main_loop qemu_cleanup; do
    case "$TCI_EXPORTS" in
      *" _${sym}"$'\n'*|*" _${sym}") ;;
      *) echo "ERROR: TCI twin does not export $sym" >&2; exit 1 ;;
    esac
  done
  echo "TCI twin exports qemu_init/qemu_main_loop/qemu_cleanup OK"
  # Identity is not TCI-ness: if the ios-tci platform flags
  # did not apply, the twin is a second JIT engine and the
  # no-JIT launch dies in qemu_init exactly like JIT.
  # The discriminator is the aarch64-tcti target path baked
  # into assert strings: present in the twin, absent in the
  # JIT engine (verified on the v1.5.27 IPA binaries). The
  # word "interpreter" appears in NEITHER binary — checking
  # for it (1.5.28) rejected a real TCTI twin in CI build
  # #65 (configure: tcg_threaded_interpreter=true), deleted
  # it, and the JIT-only frameworks were cached under the
  # same script hash, so every later build restored the
  # poisoned cache and failed the dual stamp (build #66).
  # grep -a on the binary directly, NOT strings|grep -q:
  # grep -q exits on first match, strings dies on SIGPIPE
  # ("failed to flush output", CI #67), and pipefail turns
  # a found marker into a failed check.
  if ! grep -a -q "aarch64-tcti" "$TCI_DST/qemu-tci-aarch64-softmmu"; then
    echo "ERROR: TCI twin has no aarch64-tcti marker — platform flags did not apply, refusing dual stamp" >&2
    exit 1
  fi
  echo "TCI twin aarch64-tcti marker OK"
  echo "TCI engine dependencies (must be inside the shared closure):"
  otool -L "$TCI_DST/qemu-tci-aarch64-softmmu"
  python3 - "$FRAMEWORKS_DIR" <<'PYEOF2'
import pathlib, re, subprocess, sys
fw_dir = pathlib.Path(sys.argv[1])
present = {p.name[:-len(".framework")] for p in fw_dir.glob("*.framework")}
binary = fw_dir / "qemu-tci-aarch64-softmmu.framework" / "qemu-tci-aarch64-softmmu"
out = subprocess.run(["otool", "-L", str(binary)],
                     capture_output=True, text=True, check=True).stdout
deps = set(re.findall(r"@rpath/([^/]+)\.framework/", out))
missing = deps - present
if missing:
    sys.exit(f"ERROR: TCI engine needs frameworks outside the "
             f"shared closure: {sorted(missing)} (present: {sorted(present)})")
print("TCI engine deps inside shared closure:", sorted(deps))
PYEOF2
) || {
    echo "ERROR: TCI twin build failed — dual engine required, refusing JIT-only frameworks" >&2
    rm -rf "$FRAMEWORKS_DIR/qemu-tci-aarch64-softmmu.framework"
    exit 1
  }
fi

if [ "${ALPINE_GPU_ENGINE:-0}" = "1" ]; then echo "source-gpu-$UTM_TAG" > "$FRAMEWORKS_DIR/.utm-version";
elif [ -f "$FRAMEWORKS_DIR/qemu-tci-aarch64-softmmu.framework/qemu-tci-aarch64-softmmu" ]; then echo "dual-$UTM_TAG" > "$FRAMEWORKS_DIR/.utm-version";
else echo "source-$UTM_TAG" > "$FRAMEWORKS_DIR/.utm-version"; fi
echo "Engine frameworks:"
du -sh "$FRAMEWORKS_DIR"/* | sort -h
echo "Total:"
du -sh "$FRAMEWORKS_DIR"
