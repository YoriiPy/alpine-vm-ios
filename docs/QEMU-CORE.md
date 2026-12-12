# Ядро QEMU под LinovaVM: слои, допущения, адаптация

Аудит 2026-12-12 (1.5.25): три параллельных разбора — ядро/аргументы,
configure сборки, карта слоёв приложения. База: UTM v5.0.9,
форк QEMU 10.0.12-utm, один гость aarch64-softmmu, dual JIT/TCI.

## Главный корень JIT

`splitwx` в форке по умолчанию **выключен** (`accel/tcg/tcg-all.c`).
Без `split-wx=on` QEMU идёт MAP_JIT-путём и prepare-регион
`brk #0x69` (legacy.js) вообще не выполняется — наш dual-protocol
hunk был мёртвым кодом. UTM ставит `split-wx=on`, когда нет
JIT-entitlement (SideStore/LiveContainer его срезают).
1.5.25: JIT accel явно `split-wx=on`, TCI явно `split-wx=off`
(при on интерпретатор умирает error_fatal). Комментарии про
«splitwx по умолчанию включён на Darwin» исправлены.

## Карта слоёв

| Слой | Механизм QEMU | Статус |
|---|---|---|
| CPU/JIT | TCG thread/tb-size/split-wx, max,sve=off,pmu=off | адаптировано |
| Машина | virt,gic-version=3,highmem=off,secure/virtualization=off | ок |
| Диск | virtio-blk-pci+iothread+discard, werror=enospc (1.5.25) | ок |
| argv совместимость | БЕЗ `-global virtio-pci.disable-legacy=on`: global бьёт по всем подклассам, virtio-net-pci-non-transitional свойства не имеет — fatal в qemu_init (1.5.38 stderr); modern-only устройства в global не нуждаются | исправлено 1.5.39, doctor qemu-argv-compat |
| Сеть | slirp user, hostfwd loopback SSH, ipv6=off (1.5.25) | ок |
| Дисплей | virtio-gpu → VNC loopback Raw/CopyRect → Metal | ок, Tight/Cursor/resize — спайк |
| Ввод | xhci+usb-kbd/tablet через RFB keysym | virtio-input — спайк |
| Звук | virtio-sound → wav FIFO → AVAudio | ок, микрофон — спайк |
| Управление | QMP: ack-гейтинг, события/ошибки в журнал (1.5.25) | адаптировано |
| Память | virtio-balloon + QMP balloon при давлении (1.5.25) | адаптировано, проверить на устройстве |
| Гость-агент | virtio-serial QGA порт + qemu-guest-agent в SetupScript (1.5.25) | канал есть, миграция GuestControl/файлов — следующий шаг |
| Выключение | serial poweroff + system_powerdown (ACPI в Alpine мёртв) | адаптировано |
| Снапшоты | APFS-клон остановленного диска | qcow2/migration — спайк, высокий риск |
| Файлы | base64 через serial | QGA file API / vvfat-ro / guestfwd — спайк |
| Shared folder | папка создаётся, гостю не отдаётся (тоггл врёт) | честно: не работает |
| Буфер обмена | RFB cut-text без гостевого агента | вероятно мёртв в госте, проверить |

## Сборка движка

Невалидных configure-флагов не было. 1.5.25 добавляет явные
enable (tcg/pixman/zstd/fdt=internal — без них фича молча
отваливалась) и disable балласта, который auto-включался при
нашем sysroot: gio/dbus-display, hv-balloon, replication,
colo-proxy, libusb, vmnet, pvg, spice-protocol, vnc-sasl,
auth-pam, sndio/pipewire/dsound, modules, rust и 10 блочных
форматов. png явно НЕ включается (1.5.27): libpng.pc требует
zlib, в UTM sysroot нет zlib.pc (системный libz) — meson setup
падал в CI 1.5.25; auto оставляет png выключенным, как во всех
успешных сборках до 1.5.25, VNC jpeg работает. Сознательно оставлены virtfs и vvfat: на darwin
virtio-9p может собираться (не «только Linux»), vvfat — кандидат
на shared folder; отключать их до проверки на устройстве нельзя.
GPU-путь сборки сломан (зависимости вырезаны, сборка их ждёт) —
не использовать до починки.

## Что QEMU не допускает на iOS (честные потолки)

- HVF/гипервизор недоступен, только TCG JIT/TCI.
- virtiofs: нужен vhost-user-fs демон — мёртвый путь.
- SPICE/vdagent, usbredir, coreaudio вырезаны; звук только wav FIFO.
- `--disable-tools`: qemu-img на устройстве нет.
- Migration/snapshot-load: нужен пин CPU-модели вместо max,
  совместимость JIT↔TCI vmstate не доказана.
- CPU hotplug на virt/TCG и pauth/bti/mte=off: unknown property =
  смерть qemu_init, только после query-cpu-model-expansion на устройстве.

## Порядок дальше

1. Проверить 1.5.25 на iPhone: JIT legacy.js, TCI, первый кадр.
2. QGA: guest-ping/shutdown/set-time, затем GuestControl и файлы.
3. Balloon замер jetsam на устройстве, пол tmpfs-root.
4. virtio-input, RFB Cursor/ExtendedDesktopSize, Tight A/B.
5. Shared folder: vvfat-ro или guestfwd, тоггл починить или убрать.
6. Спайки: qcow2 overlay, migration suspend, CPU hotplug.
