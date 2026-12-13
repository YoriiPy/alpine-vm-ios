#!/usr/bin/env bash
# Встроить Alpine в IPA: netboot-трио v3.21 (vmlinuz-virt +
# initramfs-virt + modloop-virt, ~34.8 МБ) скачивается на CI и
# кладётся в LinovaVM/Resources/embedded-* — XcodeGen копирует
# их в корень бандла (как engine-kind.txt), а ImageStore при
# первом запуске сидит образ из бандла в Documents без сети.
# Смысл: LocalDevVPN (нужен StikDebug JIT) убивает интернет, и
# раньше ради скачивания дистрибутива приходилось вырубать VPN,
# качать через обычный VPN и включать LocalDevVPN обратно —
# полуживой туннель после этого ронял qemu_init. С встроенным
# образом переключать VPN ради дистрибутива не надо вообще.
# Файлы в .gitignore: в репозитории их нет, только в IPA.
# Провал скачивания = провал CI: молча шипить IPA без образа
# значит вернуть переключение VPN, ради которого всё затевалось.
set -euo pipefail
cd "$(dirname "$0")/.."
DEST="LinovaVM/Resources"
CHANNEL="v3.21"
# name:minBytes:maxBytes — те же границы, что ImageStore.files:
# обрезанный файл или HTML-страница ошибки не должны попасть в IPA.
FILES=(
  "vmlinuz-virt:5000000:32000000"
  "initramfs-virt:4000000:32000000"
  "modloop-virt:8000000:64000000"
)
MIRRORS=(
  "https://dl-cdn.alpinelinux.org/alpine"
  "https://mirror.yandex.ru/mirrors/alpine"
  "https://mirror.leaseweb.com/alpine"
  "https://mirrors.tuna.tsinghua.edu.cn/alpine"
  "https://ams.edge.kernel.org/alpine"
  "https://mirrors.dotsrc.org/alpine"
)
# Собственное зеркало в GitHub Releases (трио залито в релиз
# alpine-images): GitHub доступен там, где Alpine-домены режутся.
GH_MIRROR="https://github.com/YoriiPy/alpine-vm-ios/releases/download/alpine-images"

size_of() { wc -c < "$1" | tr -d ' '; }

# Трио — одна атомарная единица: если хоть один файл отсутствует
# или бит по размеру, качаем ВСЕ ТРИ заново, с ОДНОГО зеркала,
# в staging-папку, и только потом двигаем на место. Старый
# вариант докачивал недостающий файл с сегодняшнего канала к
# старым двум (или брал файлы с разных зеркал с разным временем
# синка), а манифест ниже хэшировал получившуюся смесь и
# благословлял её: новое ядро + старый modloop = мёртвые модули
# в госте, выглядит как краш QEMU. Per-file .sha256 в netboot/
# Alpine не публикует, поэтому консистентность — только
# «все три одним заходом с одного зеркала».
all_ok=1
for entry in "${FILES[@]}"; do
  name="${entry%%:*}"; rest="${entry#*:}"
  min="${rest%%:*}"; max="${rest##*:}"
  out="$DEST/embedded-$name"
  if [ -f "$out" ]; then
    size=$(size_of "$out")
    if [ "$size" -lt "$min" ] || [ "$size" -gt "$max" ]; then
      echo "Embedded Alpine: $name битый размер $size, перекачиваю всё трио"
      all_ok=0
    fi
  else
    all_ok=0
  fi
done

if [ "$all_ok" = 1 ]; then
  echo "Embedded Alpine: трио уже на месте, пропуск"
else
  stage=$(mktemp -d "$DEST/.embedded-stage.XXXXXX")
  trap 'rm -rf "$stage"' EXIT
  ok=0
  # Собственное зеркало GitHub Releases — последним источником:
  # трио туда залито одним набором, GitHub доступен там, где
  # Alpine-домены режутся.
  for mirror in "${MIRRORS[@]}" "github"; do
    rm -f "$stage"/*
    good=1
    for entry in "${FILES[@]}"; do
      name="${entry%%:*}"; rest="${entry#*:}"
      min="${rest%%:*}"; max="${rest##*:}"
      if [ "$mirror" = "github" ]; then
        url="$GH_MIRROR/$CHANNEL-$name"
      else
        url="$mirror/$CHANNEL/releases/aarch64/netboot/$name"
      fi
      echo "Embedded Alpine: $url"
      if ! curl -fL --retry 2 --connect-timeout 20 -o "$stage/$name" "$url"; then
        good=0; break
      fi
      size=$(size_of "$stage/$name")
      if [ "$size" -lt "$min" ] || [ "$size" -gt "$max" ]; then
        echo "  размер $size вне [$min,$max], следующее зеркало целиком"
        good=0; break
      fi
    done
    if [ "$good" = 1 ]; then ok=1; break; fi
  done
  if [ "$ok" != 1 ]; then
    echo "ERROR: трио целиком не скачалось ни с одного зеркала; IPA без встроенного Alpine не шипим" >&2
    exit 1
  fi
  for entry in "${FILES[@]}"; do
    name="${entry%%:*}"
    mv "$stage/$name" "$DEST/embedded-$name"
    echo "Embedded Alpine: $name готов ($(size_of "$DEST/embedded-$name") байт)"
  done
  rm -rf "$stage"
  trap - EXIT
fi

# Манифест с SHA-256: ImageStore сверяет сид с ним до копирования,
# битый бандл уходит в обычную сетевую загрузку, а не в qemu_init.
python3 - <<'PYEOF'
import hashlib, json, pathlib
dest = pathlib.Path("LinovaVM/Resources")
files = []
total = 0
for name in ("vmlinuz-virt", "initramfs-virt", "modloop-virt"):
    data = (dest / f"embedded-{name}").read_bytes()
    total += len(data)
    files.append({"name": name, "bytes": len(data),
                  "sha256": hashlib.sha256(data).hexdigest()})
manifest = {"packID": "alpine-321", "channel": "v3.21",
            "files": files}
(dest / "embedded-alpine-manifest.json").write_text(
    json.dumps(manifest, indent=2, sort_keys=True) + "\n")
print(f"Embedded Alpine trio: {total} байт "
      f"({total / 1048576:.1f} MiB) в IPA")
PYEOF
ls -lh "$DEST"/embedded-*
