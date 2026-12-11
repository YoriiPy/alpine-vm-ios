#!/usr/bin/env bash
# Общий шаг сборки LinovaVM.ipa для всех Mac CI:
# GitHub Actions, Codemagic, Bitrise, CircleCI, Appcircle (custom script).
# ENGINE=source (план А, фолбэк план Б) | extract (план Б) | gpu (эксперимент).
set -euo pipefail
cd "$(dirname "$0")/.."
ENGINE="${ENGINE:-source}"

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
  26.*|2[7-9].*|[3-9][0-9].*) ;;
  *) echo "ERROR: нужен iOS 26 SDK для Liquid Glass, на раннере $SDK"; exit 1 ;;
esac

echo "== Build tools =="
brew list xcodegen >/dev/null 2>&1 || brew install xcodegen
if [ ! -d Frameworks/qemu-aarch64-softmmu.framework ]; then
  brew install bison pkg-config gettext glib-utils nasm make meson cmake || true
  brew install llvm || true
  python3 -m pip install --break-system-packages six pyparsing setuptools pyyaml distlib mako || \
    python3 -m pip install six pyparsing setuptools pyyaml distlib mako
fi

echo "== Engine ($ENGINE) =="
# Кэш CI не знает про изменения скриптов: сверяем штамп.
STAMP=$(cat scripts/build-engine.sh scripts/build-engine-gpu.sh scripts/fetch-engine.sh | shasum -a 256 | cut -d' ' -f1)
if [ -d Frameworks/qemu-aarch64-softmmu.framework ] && [ "$(cat Frameworks/.engine-stamp 2>/dev/null)" = "$ENGINE:$STAMP" ]; then
  echo "Engine from cache ($ENGINE)"
else
  rm -rf Frameworks
  case "$ENGINE" in
    extract) bash scripts/fetch-engine.sh ;;
    gpu) bash scripts/build-engine-gpu.sh ;;  # без молчаливого фолбэка, docs/GPU.md
    *)
      if ! bash scripts/build-engine.sh; then
        echo "WARNING: plan A failed, using extracted UTM SE engine (plan B)"
        rm -rf Frameworks
        bash scripts/fetch-engine.sh
      fi
      ;;
  esac
  echo "$ENGINE:$STAMP" > Frameworks/.engine-stamp
fi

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
    out = subprocess.run(["otool", "-L", str(binary)], capture_output=True, text=True).stdout
    for dep in re.findall(r"@rpath/([^/]+)\.framework/", out):
        if dep not in present:
            missing.add(dep)
if missing:
    sys.exit(f"Missing @rpath frameworks: {sorted(missing)}")
print("All @rpath dependencies present:", len(present), "frameworks")
PYEOF

echo "== Sync project.yml framework list =="
python3 - <<'PYEOF'
import pathlib, re
present = sorted(p.name[:-len(".framework")] for p in pathlib.Path("Frameworks").glob("*.framework"))
deps = "\n".join(
    f"      - framework: Frameworks/{fw}.framework\n        embed: true\n        codeSign: true"
    for fw in present)
yml = pathlib.Path("project.yml").read_text()
yml = re.sub(r"(    dependencies:\n)(?:.*\n)*?(    info:)",
             lambda m: m.group(1) + deps + "\n" + m.group(2), yml, count=1)
pathlib.Path("project.yml").write_text(yml)
print("project.yml dependencies:", present)
PYEOF

echo "== Generate Xcode project / build unsigned =="
xcodegen generate
xcodebuild -project LinovaVM.xcodeproj \
  -scheme LinovaVM \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  build

echo "== Package IPA =="
APP=build/Build/Products/Release-iphoneos/LinovaVM.app
test -d "$APP" || { echo "ERROR: LinovaVM.app not produced"; find build -maxdepth 4; exit 1; }
test -d "$APP/Frameworks/qemu-aarch64-softmmu.framework" || { echo "ERROR: QEMU engine missing from app bundle"; ls "$APP"; exit 1; }
plutil -p "$APP/Info.plist" | head -30
rm -rf Payload LinovaVM.ipa
mkdir -p Payload
cp -R "$APP" Payload/
zip -qry LinovaVM.ipa Payload
echo "IPA size:"
du -h LinovaVM.ipa
echo "Frameworks inside IPA:"
unzip -l LinovaVM.ipa | grep -o 'Frameworks/[^/]*\.framework' | sort -u
