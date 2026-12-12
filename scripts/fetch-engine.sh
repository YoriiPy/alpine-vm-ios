#!/usr/bin/env bash
# Fetch the QEMU engine frameworks from a pinned UTM SE release.
#
# We ship only an ARM64 guest (Alpine aarch64), so out of the seven
# qemu-*-softmmu frameworks in UTM SE we extract just
# qemu-aarch64-softmmu plus its @rpath dependencies. That is the main
# size win over UTM SE itself.
#
# Idempotent: if Frameworks/ already contains every framework and the
# stamp file matches the pinned version, do nothing.
set -euo pipefail

echo "WARNING: UTM SE engine is TCI - NO JIT. legacy.js cannot help this build."

UTM_VERSION="5.0.9-2"
UTM_IPA_URL="https://github.com/utmapp/UTM/releases/download/v${UTM_VERSION}/UTM-SE.ipa"
# SHA-256 of UTM-SE.ipa for v5.0.9-2, computed from the release asset.
UTM_IPA_SHA256="cb640d26b6edf710ef2469c05d88b3a19225ff3a3169fa7a966bd2031fe10330"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FRAMEWORKS_DIR="$ROOT/Frameworks"
STAMP="$FRAMEWORKS_DIR/.utm-version"

# qemu-aarch64-softmmu and its non-system @rpath dependencies.
# Full transitive closure verified by parsing the Mach-O load commands
# of qemu-aarch64-softmmu and, recursively, of every framework it pulls
# in (spice-server drags in openssl/opus/gstreamer, virglrenderer drags
# in vulkan). The CI step re-checks with otool -L and fails if anything
# @rpath is missing from here.
WANTED=(
  qemu-aarch64-softmmu
  pixman-1.0
  jpeg.62
  epoxy.0
  zstd.1
  slirp.0
  spice-server.1
  virglrenderer.1
  vulkan.1
  glib-2.0.0
  gio-2.0.0
  gobject-2.0.0
  gmodule-2.0.0
  intl.8
  iconv.2
  ffi.8
  ssl.1.1
  crypto.1.1
  opus.0
  gstreamer-1.0.0
  gstbase-1.0.0
  gstapp-1.0.0
)

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$UTM_VERSION" ]; then
  missing=0
  for fw in "${WANTED[@]}"; do
    # Binary, not just the directory: a partial cache restore can
    # leave empty .framework shells behind a matching stamp.
    [ -f "$FRAMEWORKS_DIR/$fw.framework/$fw" ] || missing=1
  done
  if [ "$missing" -eq 0 ]; then
    echo "Frameworks already extracted (UTM SE $UTM_VERSION), skipping download."
    du -sh "$FRAMEWORKS_DIR"
    exit 0
  fi
fi

# The extracted QEMU framework alone is ~183 MB uncompressed; do not
# assume /tmp has room (small tmpfs). Work under the project by default.
mkdir -p "$ROOT/.tmp"
TMP="$(mktemp -d "$ROOT/.tmp/fetch-engine.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

if [ -n "${UTM_IPA_FILE:-}" ] && [ -f "$UTM_IPA_FILE" ]; then
  echo "Using local IPA: $UTM_IPA_FILE"
  cp "$UTM_IPA_FILE" "$TMP/UTM-SE.ipa"
else
  echo "Downloading UTM SE $UTM_VERSION IPA..."
  curl -fL --retry 3 --proto '=https' --proto-redir '=https' \
    --connect-timeout 15 --max-time 900 \
    --max-filesize 1073741824 -o "$TMP/UTM-SE.ipa" "$UTM_IPA_URL"
fi

echo "Verifying SHA-256..."
if command -v sha256sum >/dev/null 2>&1; then
  echo "$UTM_IPA_SHA256  $TMP/UTM-SE.ipa" | sha256sum -c -
else
  echo "$UTM_IPA_SHA256  $TMP/UTM-SE.ipa" | shasum -a 256 -c -
fi

mkdir -p "$FRAMEWORKS_DIR"
# Remove stale frameworks from a previous pin, keep the directory.
find "$FRAMEWORKS_DIR" -maxdepth 1 -name '*.framework' -exec rm -rf {} +

for fw in "${WANTED[@]}"; do
  echo "Extracting $fw.framework"
  unzip -q "$TMP/UTM-SE.ipa" "Payload/UTM SE.app/Frameworks/$fw.framework/*" -d "$TMP/x" || {
    echo "ERROR: $fw.framework not found in UTM SE IPA" >&2; exit 1; }
  src="$TMP/x/Payload/UTM SE.app/Frameworks/$fw.framework"
  if [ ! -d "$src" ]; then
    echo "ERROR: $fw.framework not found in UTM SE IPA" >&2
    exit 1
  fi
  # Strip the original code signature: the app is re-signed as a whole
  # by AltStore/SideStore (or Xcode), and a stale signature breaks that.
  rm -rf "$src/_CodeSignature"
  # Headers/module maps are dead weight inside the IPA (the app
  # links via its bridging header). Strip local symbols too:
  # exported symbols (qemu_init etc.) are preserved by strip -x.
  # Note: strip needs the Xcode toolchain; on Linux CI-less runs
  # it is skipped and only the pruning applies.
  rm -rf "$src/Headers" "$src/Modules" "$src/PrivateHeaders"
  if command -v strip >/dev/null 2>&1 && [ "$(uname)" = "Darwin" ]; then
    strip -x "$src/$fw" || true
  fi
  cp -R "$src" "$FRAMEWORKS_DIR/"
done

echo "$UTM_VERSION" > "$STAMP"
echo "Extracted frameworks:"
du -sh "$FRAMEWORKS_DIR"/* | sort -h
echo "Total:"
du -sh "$FRAMEWORKS_DIR"
