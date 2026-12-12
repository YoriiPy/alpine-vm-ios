#!/usr/bin/env bash
# Общий шаг сборки LinovaVM.ipa для всех Mac CI:
# GitHub Actions, Codemagic, Bitrise, CircleCI, Appcircle (custom script).
# ENGINE=source (план А, фолбэк план Б) | extract (план Б) | gpu (эксперимент).
set -euo pipefail
cd "$(dirname "$0")/.."
ENGINE="${ENGINE:-source}"
case "$ENGINE" in
  source|extract|gpu) ;;
  *) echo "ERROR: ENGINE must be source|extract|gpu, got '$ENGINE'" >&2; exit 1 ;;
esac

echo "== Xcode / iOS SDK =="
# Выбираем самый новый Xcode на раннере, если есть несколько.
LATEST=$(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V | tail -1 || true)
if [ -n "${LATEST:-}" ]; then
  sudo xcode-select -s "$LATEST/Contents/Developer" 2>/dev/null || \
    xcode-select -s "$LATEST/Contents/Developer" 2>/dev/null || true
  echo "Selected $LATEST"
fi
xcodebuild -version
SDK=$(xcrun --sdk iphoneos --show-sdk-version)
echo "iPhoneOS SDK: $SDK"
case "$SDK" in
  26|26.*|2[7-9].*|[3-9][0-9].*) ;;
  *) echo "ERROR: нужен iOS 26 SDK для Liquid Glass, на раннере $SDK"; exit 1 ;;
esac

echo "== Build tools =="
brew list xcodegen >/dev/null 2>&1 || brew install xcodegen

echo "== Engine ($ENGINE) =="
# Кэш CI не знает про изменения скриптов: сверяем штамп. Штамп
# пишется по ФАКТИЧЕСКОМУ движку: fallback extract под штампом
# source отравил бы кэш (следующий source-ран молча взял бы extract
# и никогда не перепробовал план А).
STAMP=$(cat scripts/build-engine.sh scripts/build-engine-gpu.sh scripts/fetch-engine.sh | shasum -a 256 | cut -d' ' -f1)
if [ -f Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu ] && [ "$(cat Frameworks/.engine-stamp 2>/dev/null)" = "$ENGINE:$STAMP" ]; then
  echo "Engine from cache ($ENGINE)"
else
  if [ "$ENGINE" != "extract" ]; then
    brew install bison pkg-config gettext glib-utils nasm make meson cmake
    brew install llvm
    python3 -m pip install --break-system-packages six pyparsing setuptools pyyaml distlib mako || \
      python3 -m pip install six pyparsing setuptools pyyaml distlib mako
  fi
  rm -rf Frameworks
  ACTUAL="$ENGINE"
  case "$ENGINE" in
    extract) bash scripts/fetch-engine.sh ;;
    gpu) bash scripts/build-engine-gpu.sh ;;  # без молчаливого фолбэка, docs/GPU.md
    source)
      # No silent extract fallback: a failed source build must
      # fail the CI, not ship a no-JIT IPA labelled as a release
      # (runs 43-45). Extract only when ENGINE=extract explicitly.
      bash scripts/build-engine.sh
      ;;
  esac
  test -f Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu || {
    echo "ERROR: engine build produced no qemu-aarch64-softmmu binary" >&2; exit 1; }
  echo "$ACTUAL:$STAMP" > Frameworks/.engine-stamp
  if [ "$ACTUAL" != "$ENGINE" ]; then
    echo "WARNING: requested $ENGINE, packaged engine is $ACTUAL"
  fi
fi

# Stamp the ACTUAL engine kind into the bundle (same as GitHub
# workflow): without this, non-GitHub CI shipped the stale
# engine-kind.txt and the app lied about JIT availability.
ACTUAL_KIND="$(cut -d: -f1 Frameworks/.engine-stamp 2>/dev/null || echo "$ENGINE")"
# A successful source build is now dual-engine (JIT + TCI
# twin); stamp what is actually in the bundle.
if [ "$ACTUAL_KIND" = "source" ] && [ -f Frameworks/qemu-tci-aarch64-softmmu.framework/qemu-tci-aarch64-softmmu ]; then
  ACTUAL_KIND="dual"
fi
# Release source builds must be dual: a TCI twin build
# failure used to cache/ship JIT-only silently (no-JIT
# launch dead). Fail loudly instead.
if [ "$ENGINE" = "source" ] && [ "$ACTUAL_KIND" != "dual" ]; then
  echo "ERROR: source build is not dual (kind=$ACTUAL_KIND); TCI twin missing, refusing JIT-only release" >&2; exit 1
fi
echo "$ACTUAL_KIND" > LinovaVM/Resources/engine-kind.txt
echo "$ACTUAL_KIND $(cat scripts/build-engine.sh scripts/build-engine-gpu.sh scripts/fetch-engine.sh | shasum -a 256 | cut -c1-12) ${CI_COMMIT_SHA:-${GITHUB_SHA:-local}}" > LinovaVM/Resources/engine-build.txt
echo "Engine kind stamped: $ACTUAL_KIND"

echo "== Verify engine dependencies =="
ls Frameworks
otool -L Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu
python3 - <<'PYEOF'
import pathlib, re, subprocess, sys
fw_dir = pathlib.Path("Frameworks")
present = {p.name[:-len(".framework")] for p in fw_dir.glob("*.framework")}
missing = set()
for fw in sorted(present):
    binary = fw_dir / f"{fw}.framework" / fw
    if not binary.is_file():
        sys.exit(f"Framework binary missing: {binary}")
    r = subprocess.run(["otool", "-L", str(binary)], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"otool failed for {binary}: {r.stderr.strip()}")
    out = r.stdout
    for dep in re.findall(r"@rpath/([^/]+)\.framework/", out):
        if dep not in present:
            missing.add(dep)
if missing:
    sys.exit(f"Missing @rpath frameworks: {sorted(missing)}")
print("All @rpath dependencies present:", len(present), "frameworks")
# LiveContainer process is arm64: an arm64e slice or a
# minos above the deployment target kills the linked
# engine before main / TCI at dlopen, with no UI at all.
for fw in sorted(present):
    binary = fw_dir / f"{fw}.framework" / fw
    archs = subprocess.run(["lipo", "-archs", str(binary)],
        capture_output=True, text=True).stdout.split()
    if archs != ["arm64"]:
        sys.exit(f"{fw}: archs {archs}, need exactly [arm64] "
                 f"(LiveContainer host is arm64)")
print("All frameworks arm64-only (LiveContainer-safe)")
PYEOF

# Every device/property argv names must exist in the built
# binary, else first proof is a qemu_init fatal on the phone
# (disable-legacy class). Check both twins when present.
for fw in Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu Frameworks/qemu-tci-aarch64-softmmu.framework/qemu-tci-aarch64-softmmu; do
  [ -f "$fw" ] || continue
  for dev in virtio-blk-pci virtio-net-pci virtio-gpu-pci virtio-rng-pci virtio-balloon-pci virtio-serial-pci virtio-sound-pci qemu-xhci usb-kbd usb-tablet split-wx; do
    grep -a -q "$dev" "$fw" || { echo "ERROR: $fw missing device/property $dev"; exit 1; }
  done
  echo "argv devices verified in $fw"
done

if [ "$ENGINE" = "gpu" ]; then
  # A gpu IPA without the virglrenderer/Vulkan closure is a
  # software IPA with a lying toggle: fail here, not on device.
  ls -d Frameworks/virglrenderer*.framework >/dev/null 2>&1 || {
    echo "ERROR: gpu engine missing virglrenderer framework"; ls Frameworks; exit 1; }
  ls -d Frameworks/vulkan*.framework >/dev/null 2>&1 || {
    echo "ERROR: gpu engine missing vulkan framework"; ls Frameworks; exit 1; }
  grep -a -q "virtio-gpu-gl" Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu || {
    echo "ERROR: gpu engine binary has no virtio-gpu-gl device"; exit 1; }
  echo "GPU engine verified: virglrenderer + vulkan + virtio-gpu-gl"
fi

echo "== Sync project.yml framework list =="
python3 - <<'PYEOF'
import pathlib, re
present = sorted(p.name[:-len(".framework")] for p in pathlib.Path("Frameworks").glob("*.framework"))
# Framework names land in project.yml verbatim: a poisoned cache
# dir with a newline/colon in its name would inject YAML keys
# (XcodeGen build scripts = code exec on the runner).
bad = [fw for fw in present
       if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", fw)]
if bad:
    raise SystemExit(f"unsafe framework names: {bad}")
# qemu-tci-* is embed-only: it exports the same qemu_*
# symbols as the linked JIT engine, linking both would
# duplicate-symbol the app. Runtime dlopens it for no-JIT.
deps = "\n".join(
    f"      - framework: Frameworks/{fw}.framework\n        embed: true\n        codeSign: true"
    + ("\n        link: false" if fw.startswith("qemu-tci-") else "")
    for fw in present)
if "qemu-aarch64-softmmu" not in present:
    raise SystemExit(f"qemu-aarch64-softmmu.framework missing, present: {present}")
yml = pathlib.Path("project.yml").read_text()
yml, n = re.subn(r"(    dependencies:\n)(?:.*\n)*?(    info:)",
                 lambda m: m.group(1) + deps + "\n" + m.group(2), yml, count=1)
if n != 1:
    raise SystemExit("project.yml: dependencies block not found, not synced")
pathlib.Path("project.yml").write_text(yml)
print("project.yml dependencies:", present)
PYEOF

echo "== Embedded Alpine (offline trio in IPA) =="
# No VPN toggle to download the distro: the v3.21 netboot
# trio is baked into the bundle and seeded on first launch.
# Fetch failure fails the build (script exits non-zero) —
# shipping without it silently brings the VPN swap back.
bash scripts/fetch-embedded-alpine.sh

echo "== Generate Xcode project / build unsigned =="
xcodegen generate
xcodebuild -project LinovaVM.xcodeproj \
  -scheme LinovaVM \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  build

echo "== Package IPA =="
APP=build/Build/Products/Release-iphoneos/LinovaVM.app
test -d "$APP" || { echo "ERROR: LinovaVM.app not produced"; find build -maxdepth 4; exit 1; }
test -d "$APP/Frameworks/qemu-aarch64-softmmu.framework" || { echo "ERROR: QEMU engine missing from app bundle"; ls "$APP"; exit 1; }
if [ "$ACTUAL_KIND" = "dual" ]; then
  test -f "$APP/Frameworks/qemu-tci-aarch64-softmmu.framework/qemu-tci-aarch64-softmmu" || { echo "ERROR: dual stamp but TCI engine missing from app bundle"; ls "$APP/Frameworks"; exit 1; }
  echo "Dual engine packaged: JIT + TCI (no-JIT launches work)"
fi
# Extensionless trio is skipped by the XcodeGen resource
# scan (manifest .json copied, trio not, CI #68):
# copy explicitly into the bundle root pre-signing.
cp LinovaVM/Resources/embedded-vmlinuz-virt LinovaVM/Resources/embedded-initramfs-virt LinovaVM/Resources/embedded-modloop-virt LinovaVM/Resources/embedded-alpine-manifest.json LinovaVM/Resources/engine-kind.txt LinovaVM/Resources/engine-build.txt "$APP/"
for f in embedded-vmlinuz-virt embedded-initramfs-virt embedded-modloop-virt embedded-alpine-manifest.json engine-kind.txt engine-build.txt; do
  test -f "$APP/$f" || { echo "ERROR: embedded Alpine $f missing from app bundle"; ls "$APP"; exit 1; }
done
echo "Embedded Alpine packaged (offline first launch, no VPN toggle):"
du -h "$APP"/embedded-*
plutil -p "$APP/Info.plist" | head -30 || true
# Ad-hoc sign with entitlements: Xcode built unsigned
# (CODE_SIGNING_ALLOWED=NO), so without this the IPA carries no
# entitlements at all and get-task-allow / increased-memory-limit
# never reach SideStore/AltStore to preserve. Frameworks first,
# then the app (deep signing would stamp app entitlements onto
# every framework).
# Recursive: nested Mach-O inside frameworks (gstreamer
# plugins, MoltenVK) must carry a signature too — the
# LiveContainer re-signer may only walk linked deps, and
# an ad-hoc foreign-team nested binary dies in dyld
# library validation at dlopen.
find "$APP/Frameworks" -type f | while read -r f; do
  if file "$f" | grep -q "Mach-O"; then
    codesign --force --sign - "$f" 2>/dev/null || true
  fi
done
for fw in "$APP"/Frameworks/*.framework; do
  [ -d "$fw" ] || continue
  codesign --force --sign - "$fw"
done
codesign --force --sign - \
  --entitlements LinovaVM/Resources/LinovaVM.entitlements "$APP"
codesign --verify --deep "$APP"
rm -rf Payload LinovaVM.ipa
mkdir -p Payload
cp -R "$APP" Payload/
zip -qry LinovaVM.ipa Payload
echo "IPA size:"
du -h LinovaVM.ipa
echo "Frameworks inside IPA:"
unzip -l LinovaVM.ipa | grep -o 'Frameworks/[^/]*\.framework' | sort -u
