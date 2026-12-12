# 🧪 SIMULATION — симуляция работоспособности без Мака и iPhone

Дата: 2026-12-11. Среда: Linux VM x86_64, 4 CPU, ~8 ГБ RAM. Мака и iPhone нет,
поэтому симулировалось всё, что можно запустить честно на Linux.

## ✅ Что реально запустилось

### 1. Настоящий Alpine aarch64 в QEMU (главный тест)
- QEMU поставлен без sudo: apt download 20 deb-пакетов qemu-system-arm
  8.2.2, распакованы в `sim/qemu-root/`. `qemu-system-aarch64 --version` работает.
- Скачаны настоящие Alpine 3.21 aarch64 netboot: vmlinuz-virt (9 675 264 Б),
  initramfs-virt (8 746 429 Б), modloop-virt (16 359 424 Б), SHA-256 посчитаны.
- Initramfs разобран: 290 файлов, ядро 6.12.115-0-virt, все модули из bootargs
  Engine.swift на месте (virtio_blk/net/gpu, xhci, usbhid, squashfs, vfat...).
- Загрузка с теми же bootargs, что в Engine.swift (diskless, ip=dhcp,
  alpine_repo, модули), serial в лог, скрипт `sim/boot_alpine.py`:
  - **login prompt за 135,0 с** кросс-TCG x86→aarch64, root без пароля;
  - `Linux localhost 6.12.115-0-virt aarch64`, Alpine **3.21.10**;
  - DHCP: eth0 **10.0.2.15/24** через slirp;
  - `/dev/vda`, `/dev/vdb` на месте; `/dev/dri/card0` + `renderD128`,
    vendor 0x1af4 (virtio-gpu живёт);
  - ручной mount modloop squashfs работает, `apk update` OK.
- Внешний https-репозиторий из гостя недоступен в этой среде (egress только
  через прокси хоста, slirp гостя его не видит) — ограничение среды, не iOS.
  Обход: локальное зеркало репозитория (`sim/make_local_repo.py`, 51 пакет,
  HTTP :8765), гость ставил с `http://10.0.2.2:8765/...`.

### 2. Persistence: диск, apkovl, перезагрузка
- fdisk-последовательность SetupScript создала /dev/vda1, mkfs.vfat ALPINE,
  mount 4.0G, setup-apkcache, пользователь gasan (uid 1000).
- **Перезагрузка с того же диска**: overlay применился — `/etc/apk/world`
  восстановлен (acpid, dosfstools, e2fsprogs, openssl, util-linux),
  `id gasan` = uid=1000, на vda1 лежат `localhost.apkovl.tar.gz` и `cache/`.
- Неполнота локального зеркала (нет подпакетов util-linux: lsblk, lscpu,
  logger, partx, fstrim, findmnt, setpriv, libcap-ng, acpid-openrc) — артефакт
  зеркала, не проекта; в реальном репозитории Alpine они есть.

### 3. VNC/RFB протокол
- Живой QEMU VNC проверен `sim/rfb_probe.py` байтами VNCClient.swift:
  RFB 003.008, security None, ServerInit 1280×720, SetPixelFormat,
  SetEncodings [CopyRect, Raw, DesktopSize -223], полный кадр Raw,
  pointer/key/ClientCutText — **RFB_PROBE_OK**.
- Мок-сервер `sim/rfb_mock_server.py`: Raw 64×64, CopyRect,
  DesktopSize 960×540, ввод и cut-text — **RFB_MOCK_OK**.

### 4. Логика и статика
- Governor mirror (`sim/governor_test.py`): **33 кейса пройдено**, drift-guard
  по константам DeviceGovernor.swift.
- Core tests (`tests/core_tests.cpp`): зелёные; diagonal union 3600 КБ против
  tiles 36 КБ (в 100 раз меньше объём копий, не FPS).
- Статический анализ Swift: 26 файлов ~5950 строк, баланс скобок 26/26,
  импорты iOS 17, API новее iOS 17 только glassEffect под `#available`,
  TODO/try!/fatalError/as! — ноль, дублей типов нет, bridging core 22=22.
- `bash -n` всех scripts/*.sh OK; YAML project.yml и workflow валиден;
  shellcheck в среде недоступен; py_compile sim-скриптов OK.
- fetch-engine: URL UTM-SE.ipa v5.0.9-2 живой (302→200); полный прогон
  извлечения делался ранее, идемпотентен.

## 🐛 Найденные баги и исправления
1. **`lbu commit -d /media/vda1` неверно** — `-d` это удаление старых overlay,
   media только floppy/usb. Правильно `LBU_BACKUPDIR=/media/vda1 lbu commit -d`
   (проверено в госте: создал localhost.apkovl.tar.gz). Исправлено в
   SetupScript.swift, VMController.swift, ContentView.swift, README.md.
2. **ACPI powerdown не работает вообще**: ядро Alpine virt — `ACPI: Interpreter
   disabled`, acpid падает (`cannot open input layer`), QMP system_powerdown
   игнорируется 50+ с, `acpi=on` в machine не помогает. Исправлено:
   VMController.stop() ждёт 15 с и падает в QMP quit; комментарий в
   SetupScript честно помечен best-effort.
3. **VNCClient.makeImage force-unwrap до guard** — при пустых pixels мог
   крашить. Guard до доступа к буферу + `Data(pixels)`.
4. **Mount FAT сразу после mkfs.vfat** один раз дал Invalid argument.
   В SetupScript добавлены sync, mdev -s, sleep, retry mount.
5. **/lib/modules отсутствовал** в diskless root, modprobe не работал,
   служба modloop не стартовала. В SetupScript добавлен symlink на
   /media/modloop/modules.

## ❌ Что симуляция НЕ доказывает
- Компиляцию Swift/Xcode (нужен iOS 26 SDK), подпись IPA, SideStore/AltStore.
- JIT-активацию, MAP_JIT исполнение на iOS 26, StikDebug/SideStore.
- Metal-рендер, Liquid Glass, нагрев/батарею/FPS на iPhone 16.
- Аппаратный GPU VirGL/Venus/MoltenVK.
- XFCE/LightDM первый запуск: community-пакеты в локальное зеркало не
  собирались, кросс-TCG медленный — главный непокрытый кусок SetupScript.
- Внешний https alpine_repo из initramfs на реальном телефоне.

## 📁 Артефакты
`sim/boot_alpine.py`, `sim/rfb_probe.py`, `sim/rfb_mock_server.py`,
`sim/governor_test.py`, `sim/make_local_repo.py`, `sim/guest_checks.py`,
логи в `sim/run/`. Тяжёлые бинари sim/ (329 МБ) в zip не кладутся.

## 🔍 Валидация сборки (read-only аудит + исправления)
- YAML project.yml/workflow парсятся; пути project.yml на месте; 22 фреймворка
  project.yml = 22 WANTED fetch-engine; bash -n всех скриптов и run-блоков OK;
  UTM-SE.ipa v5.0.9-2 URL живой, SHA-256 запинен в скрипте.
- 🔴 **Plan A падал в самом конце**: патч вырезал gstreamer, но не финальный
  `remove_shared_gst_plugins` — find по отсутствующему каталогу под set -e.
  Исправлено: вызов нейтрализуется в патче build-engine.sh.
- 🔴 **GPU-сборка сломана**: замена build_qemu_dependencies выбрасывала
  angle/epoxy/vulkan/virglrenderer, клон Mesa вырезался при живом
  build_vulkan_drivers. Исправлено: в GPU-режиме upstream-зависимости и
  клон Mesa сохраняются.
- ⚠️ **Отравление кэша CI**: fallback extract кэшировался под ключом source.
  Исправлено: cache/restore + cache/save только для запрошенного движка.
- Мелочи без исправления: Info.plist генерируется XcodeGen (не в gitignore),
  HEADER_SEARCH_PATHS на удаляемый Headers/ (предупреждение, не фатально),
  скрипты не executable (CI зовёт через bash), summary workflow врёт про
  fallback для gpu. Раннер macos-26 офлайн не верифицируем.

## User harness без Mac (2026-12-12)

`tests/user_harness.py` — имитация обычного пользователя локально.
Честно: IPA на Linux не запускается (нет iOS-симулятора, SwiftUI,
Metal, iOS-QEMU и JIT-отладчика; Swift на этой машине нет).
Harness гоняет поведенческую модель: drift-guard извлекает VMState,
sanitize-диапазоны и капы из Swift, 7 сценариев пользователя,
fuzz действий (50k шагов × seed), fuzz конфига и RFB-длин,
инварианты после каждого шага. Нашёл реальный баг: ручной
resume() будил JIT-гостя при мёртвом туннеле — исправлено в
VMController (гость ждёт возврата JIT). Настоящий запуск IPA —
только Mac + Xcode Simulator (без JIT/TCI-движка гость там не
стартует) или iPhone Гасана; CI собирает, но не запускает UI.
