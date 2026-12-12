# Совместимость всего стека LinovaVM

Карта «что используется → с чем должно совпадать → где проверяется».
Собрана в 1.5.26 аудитом всех слоёв. Doctor-контракты
(`tests/doctor.py`) сторожат пункты, помеченные 🩺.

## Хост: iOS / LiveContainer / JIT

| Используется | Совместимость | Проверка |
|---|---|---|
| iOS 17 deployment target, Swift 5.9 | Liquid Glass `glassEffect` только за `#available(iOS 26)`, компиляция требует Xcode с iOS 26 SDK (CI: macos-15 + newest Xcode, CircleCI Xcode 26.2) | Glass.swift, workflow |
| LiveContainer (основной сценарий) | `Bundle.main` = хост: гостевой бандл через dladdr, engine-kind/TCI/версия из гостя 🩺; entitlements и Info.plist гостя игнорируются, действуют хоста; AppIntents/PiP/Files в LC не обещаются | JITManager, docs/LIVECONTAINER-JIT.md |
| StikDebug + legacy.js + LocalDevVPN 10.7.* | TXM (iOS 26/27): brk #0x69 готовит RX-регион; скрипт не выбран = вылет при живых флагах; StikDebug 3.3.x уходит на sing-box loopback — гейт 10.7.* это пока не знает, честный статус в UI | JITManager.isReadyNow, Engine final gate |
| SideStore/AltStore Enable JIT | get-task-allow в entitlements; dynamic-codesigning для TrollStore/прямой установки | LinovaVM.entitlements |
| Память/jetsam | LC: кап RAM 1024, резерв 320; fitMemory до старта; balloon от запущенной RAM 🩺; memory-pressure observer один раз, пауза по давлению — отдельная причина 🩺 | Stability, VMController |
| Сокеты serial/QMP/QGA, FIFO звука | sun_path 104 байта; самый короткий каталог; per-instance тег (два гостя LC делят pid); unlink всех сокетов перед стартом 🩺 | ImageStore, Engine |
| Фон/сворачивание | пауза только на .background; resume перепроверяет JIT живьём; background task на доставку QMP-паузы | VMController.handleScenePhase |

## Движок: QEMU форк UTM

| Используется | Совместимость | Проверка |
|---|---|---|
| JIT-движок (linked) + TCI-близнец (dlopen RTLD_NOW, identity всех 3 символов, один образ) | Одинаковые экспорты qemu_* — линковать оба нельзя | Engine.resolveEngine 🩺 |
| accel JIT `split-wx=on`, TCI `split-wx=off` | Форк default off: без on legacy.js мёртв; TCI splitwx убивает | Engine.accelArg 🩺 |
| Устройства: virtio-blk/net/rng/balloon/sound/gpu(-gl)/serial+QGA, qemu-xhci+usb-kbd/tablet, slirp, VNC, wav audiodev | Все должны быть собраны в движке: configure явные enable/disable, GPU-устройство только на gpu-сборке, иначе software до qemu_init; БЕЗ `-global virtio-pci.disable-legacy` (fatal на non-transitional, 1.5.38) 🩺 | scripts/build-engine.sh, Engine |
| QMP | Handshake greeting→capabilities→ack, очередь до ack, события в журнал 🩺 | Engine QMP |
| Сборка: arm64 only, рекурсивная подпись Mach-O, @loader_path rpath | arm64e убил бы до UI; в LC @executable_path = каталог хоста | CI, build-engine.sh |
| CI: GitHub Actions (основной), Codemagic/Bitrise/CircleCI (запасные) | Везде Xcode 26 SDK обязателен; штамп engine-kind dual обязателен для публикации | .github/workflows, codemagic.yaml |

## Гость: Alpine aarch64 virt

| Используется | Совместимость | Проверка |
|---|---|---|
| Образы: v3.21 / latest-stable / edge (vmlinuz+initramfs+modloop) | apk-репозиторий обязан совпадать с каналом активного пака 🩺; в госте канал выводится из /etc/alpine-release | ImageStore, Engine bootargs, SetupScript |
| Прямая загрузка ядра, diskless tmpfs + apkovl на FAT /dev/vda1, modloop /dev/vdb | ext4 в initramfs нет — FAT; модули только через modloop-линк | SetupScript |
| XFCE + LightDM + Xorg + mesa-dri-gallium | community-репозиторий; virtio-gpu программный по умолчанию, virgl/venus только gpu-движок + mesa-vulkan-virtio | SetupScript, docs/GPU.md |
| virtio-sound + snd_virtio + ALSA | 48 кГц стерео s16 = родная частота iPhone; TCI звук выключен до доказанного запуска | GuestAudio, Engine |
| Сеть slirp NAT, SSH hostfwd только 127.0.0.1 | ipv6=off; известный логин гостя не торчит в LAN | Engine netdev |
| QGA qemu-guest-agent поверх virtio-serial | Пакет в госте + модуль virtio_console; --disable-guest-agent режет только host-бинарник | SetupScript, Engine |
| Serial-консоль | GuestControl/файлы/ИИ-команды; маркеры целой строкой, UUID-тег | GuestControl |

## Протоколы хост↔гость

| Протокол | Совместимость |
|---|---|
| VNC RFB 3.8, security=None, loopback | Поколения подключений разделены generation+recvLock; размер кадра капится против guest-controlled аллокаций; loopback без аутентификации — известный риск, порт выбирается probe-ом |
| Metal-рендер кадра | Runtime-шейдер; UIScreen.main.scale — риск на iPad/LC, проверить на устройстве |
| GameController | Физический пад + сенсорный; wireless discovery в LC зависит от Bluetooth-разрешения хоста |
| ReplayKit Instant Replay | В LC пишет экран хоста целиком — честное предупреждение нужно в UI |
| TipKit/AppIntents/Photos | В LC действуют разрешения/бандл хоста; фичи могут молча не работать |

## Известные честные пределы

- Первый brk-краш мёртвого/невыбранного legacy.js из процесса не виден.
- Гейт JIT знает только туннель 10.7.*; sing-box loopback StikDebug 3.3.x не детектится.
- Рабочий JIT, первый кадр, XFCE, звук на iPhone Гасана не подтверждены.
- Swift без Mac не компилируется локально: проверка — CI после пуша.
