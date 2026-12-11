# Оптимизация Alpine VM

Собственные технологии ускорения (dirty-rect, коалесцинг ввода, QoS, измеритель FPS, очередь Metal compute/zero-copy) — в [BOOST.md](BOOST.md). JIT целиком (механизм, активация, параметры, тепловой профиль sustained-производительности) — в [JIT.md](JIT.md).

Честная рамка: здесь нет выдуманных процентов. Каждая строка —
механизм выигрыша и способ проверить. «Замер» — измерено в этой
среде; «оценка» — следует из механизма, проверяется только на
Mac/iPhone.

Замеры на момент написания: проект 174 520 байт исходников,
2 325 строк Swift+скриптов, иконка 12 КБ. Размер IPA не замерен
(нет Mac): план Б ~35 МБ, план А оценка 20–28 МБ против 226 МБ
UTM SE — см. README/ATTRIBUTION.

## Потолок: почему не «пару процентов потерь»

Настоящий гипервизор на актуальных iOS обычным приложениям
недоступен. Hypervisor.framework Apple не поставляет для iOS и не
подписывает профили с нужными entitlement; исторически он работал
только на M1 iPad с TrollStore/джейлбрейком на старых iOS
(UTM discussions #4398, #4442). На iPhone 16 с актуальной iOS
потолок — QEMU TCG с JIT, активированным через отладчик
(SideStore/AltStore/StikDebug). Без активации — интерпретатор,
и никакие настройки это не исправят.

Порядок потерь TCG+JIT против натива по открытым данным: простой
скалярный код ~2–5× дороже натива, ветвящийся/интерпретируемый
хуже; замеры QEMU против нативного бэкенда на телефоне дают
~2–4× на CPU-нагрузках (Podroid docs, performance page). То есть
речь о «в разы медленнее натива», а не о процентах. Наша задача —
убрать все потери *поверх* этого потолка: лишние слои, копии,
перерисовки и фоновую работу гостя.

Минимальные потери достигаются так: гость той же архитектуры
(aarch64 на aarch64), `cpu=max`, MTTCG, большой код-кэш,
virtio-устройства вместо эмулируемых (virtio-blk/net/gpu/rng),
прямая загрузка ядра без UEFI/загрузчика, один процесс без
промежуточных слоёв между гостем и железом.

## JIT

| Что | Где | Механизм | Проверка |
|---|---|---|---|
| `thread=multi` (MTTCG) | Engine.swift | Поток на vCPU, ядра гостя реально параллельны | `top` в госте на 4 ядрах |
| `tb-size` по профилям 128/256/512 МБ | VMConfig.tbSizeMB → Engine | Код-кэш переводов: меньше повторных трансляций горячего кода XFCE/игр; Школа/Сервер легче по RAM | Время повторного запуска приложений в госте |
| `cpu=max,sve=off,pmu=off` | Engine.swift | Лучшая TCG-эмуляция минус SVE (Alpine идёт NEON-путями, SVE-состояние дорого переводить) и PMU (прерывания без пользы); `host` под TCG на iOS не существует | `cat /proc/cpuinfo`, A/B бенчмарк |
| Нет icount | Engine.swift | Детерминированное виртуальное время сериализует vCPU и убивает MTTCG | — |
| split-wx не трогаем | Engine.swift | Это механизм W^X форка UTM (MAP_JIT + write-protect), не ручка настройки | — |
| Платформа `ios`, не `ios-tci` | scripts/build-engine.sh | ios-tci — интерпретатор для App Store; `ios` сохраняет TCG JIT | Статус JIT в приложении |
| Entitlements get-task-allow + increased-memory-limit + extended-virtual-addressing | AlpineVM.entitlements | Отладчик может подключиться и включить JIT; лимиты памяти под гостя и код-кэш 512 МБ | JITManager в UI |
| JIT-проба один раз | JITManager.swift | Было mmap+munmap на каждую перерисовку SwiftUI; доступность JIT не меняется внутри процесса | Профайлер |
| Гость легче → JIT легче | SetupScript.swift | Меньше фоновых служб/анимаций = меньше кода транслировать и меньше пробуждений | `top` в госте |

Честно: tb-size значения — выбор по механизму, не замеренный
оптимум. Оптимум ищется только бенчмарками на iPhone с включённым
JIT. LTO/-O3 для движка мы не форсим: сборка идёт скриптом UTM с
их флагами, ломать их тулчейн ради неподтверждённого выигрыша —
риск не собрать вообще. arm64, не arm64e: arm64e требует
подписанных указателей и совместимости всех фреймворков, выигрыша
для TCG не даёт.

## Swift-приложение

| Что | Где | Механизм | Проверка |
|---|---|---|---|
| Frame pacing 60/30 + Metal, см. раздел графики | VNCClient/MetalDisplayView | Нет CGImage-копии и SwiftUI redraw на кадр | Instruments GPU/CPU |
| CGImage только для скриншота | VNCClient.makeImage | Per-frame путь без аллокаций вообще | Allocations |
| CopyRect encoding | VNCClient | Перемещения окон/скролл — локальный memmove, без передачи пикселей | Трафик VNC при драге окна |
| Переиспользуемый scratch-буфер | VNCClient.recvInto | Было аллокация `[UInt8]` на каждый rect | Allocations |
| memcpy/memmove построчно | VNCClient.blit/copyRect | Вместо replaceSubrange с проверками границ на строку | CPU при полном кадре |
| TCP_NODELAY | VNCClient.run | Указатель/клавиши без задержки Nagle | Отзывчивость мыши |
| Консоль: coalescing 100 мс, кап 60k | VMController.ConsoleStore | Было @Published на каждый чанк serial + layout Text до 200k символов | CPU при загрузке гостя |
| Терминал — отдельный Observable | ContentView.TerminalView | Вывод serial не перерисовывает экран и статус-бар | SwiftUI redraws |
| DisplayView не наблюдает VMController | DisplayView | Перерисовка только по кадру VNC, не по любому изменению VM | SwiftUI redraws |
| Coalescing указателя 60/с, ≥2pt | DisplayView.dragGesture | DragGesture на частоте дисплея не флудит очередь ввода QEMU | — |
| Прогресс загрузки ≥1% | VMController.start | URLSession progress не перерисовывает UI сотни раз | — |
| Снапшоты APFS clone | VMController.cloneFile | copyfile CLONE: copy-on-write, почти мгновенно, 0 места до расхождения диска | Время снапшота, `du` |
| Swift -O, wholemodule, strip | project.yml | Оптимизация компилятора и мёртвый код | Размер .app в CI |

## QEMU и сборка

| Что | Где | Механизм | Проверка |
|---|---|---|---|
| Только aarch64-softmmu | build-engine.sh | UTM SE тащит 7 архитектур; у нас одна | Размер IPA |
| Вырезаны spice/virgl/opengl/vulkan/gstreamer/usbredir/swtpm/openssl/opus/docs/tools/capstone/plugins/xen/kvm/hvf/tpm/smartcard/аудио + curl/libnfs/libssh/rdma/vhost/linux-aio/io-uring/seccomp/debug-tcg | build-engine.sh configure | Меньше бинарь, меньше dyld-работы при старте, меньше поверхности багов | Размер фреймворков в CI |
| `--enable-strip`, strip -x, вырезаны Headers/Modules | build/fetch-engine.sh | Локальные символы и заголовки в IPA — мёртвый вес; экспорты qemu_init сохраняются | Размер IPA |
| `highmem=off,secure=off,virtualization=off` | Engine.swift | RAM гостя ≤1,5 ГБ; высокое PCI-окно, TrustZone и EL2 — лишние кодовые пути | Загрузка гостя |
| iothread + num-queues, aio=threads | Engine.swift | Блочный IO вне main loop, очереди по ядрам | `dd` в госте |
| cache=writeback, discard/detect-zeroes=unmap | Engine.swift | Хост-кэш поглощает записи; sparse-диск остаётся sparse на APFS | Размер файла диска |
| Разрешение 1280×720, Игры 960×540 | Engine/VMConfig | Меньше пикселей копировать VNC и компоновать XFCE; Игры — FPS важнее чёткости | FPS/отзывчивость |
| bootargs quiet/loglevel=3/mitigations=off/nowatchdog/skew_tick=1/audit=0/init_on_alloc=0/init_on_free=0 | Engine.swift | Меньше логов, ветвлений, watchdog/audit-пробуждений и занулений для трансляции; тики разнесены по vCPU | Время загрузки, температура |

## Гость Alpine

| Что | Где | Механизм | Проверка |
|---|---|---|---|
| XFCE без композитинга | SetupScript | Каждый композитированный кадр — CPU гостя + пиксели VNC | Отзывчивость окон |
| Удалены screensaver/power-manager | SetupScript | Нет idle-циклов в VM | `top` в госте |
| zram 256 МБ + swappiness=10 | SetupScript | Diskless root — tmpfs; без swap пик памяти = OOM, zram даёт запас ценой малого CPU | `free -m`, zramctl |
| sysctl dirty_ratio/printk | SetupScript | Батчинг записи на FAT-раздел, тише логи | — |
| LightDM autologin | SetupScript | Нет экрана пароля рендерить и вводить с телефона | Время до рабочего стола |
| apk update только при добавлении community | VMConfig.Preset | Было перекачивание индексов на каждый пресет | Время пресета |
| apk-кэш на диске, apkovl | SetupScript | Пакеты восстанавливаются без сети после ребута | Ребут без сети |

Формат /etc/conf.d/zram-init (num_devices/type0/size0) — по
пакету zram-init в Alpine; проверить при первом запуске гостя.

## Графика и игры

Цель честная: минимум *видимых* потерь — задержка ввода,
плавность XFCE, лёгкие 2D-игры и эмуляторы. «Без потерь»
недостижимо: гость программно рендерит каждый пиксель, TCG в
разы медленнее натива, GPU-ускорения в текущей сборке нет.

### Путь кадра: было -> стало

Было: VNC Raw -> memcpy в Data -> CGImage -> SwiftUI Image,
перерисовка иерархии на каждый кадр, публикация <=30 fps.

Стало (MetalDisplayView.swift): VNC Raw+CopyRect -> пиксельный
буфер -> `MTLTexture.replace(region:)` в переиспользуемую
текстуру -> fullscreen-triangle шейдер, nearest-neighbour
масштабирование на GPU. Ноль аллокаций на кадр, ноль SwiftUI
redraw (MTKView draw-on-demand по frameVersion), CGImage только
по запросу для скриншота. Одна копия пикселей на кадр осталась
(сокет -> буфер, буфер -> текстура): убрать её полностью можно
только shared-memory дисплеем QEMU, которого на iOS нет.

| Что | Где | Механизм | Проверка |
|---|---|---|---|
| Metal-рендер, переиспользуемая текстура | MetalDisplayView | GPU-масштаб вместо CGImage+SwiftUI redraw; нет Data-копии кадра | Instruments GPU/CPU при драге окна |
| Frame pacing 60 с JIT / 30 без, настройка в UI | VNCClient.publishFrame, SettingsView | Плавность под реальную скорость гостя; coalescing ждёт только остаток интервала, не добавляет кадр задержки ввода | Отзывчивость мыши |
| Raw+CopyRect, без ZRLE/Tight/JPEG | VNCClient handshake | Loopback: 1280x720x4 = 3,7 МБ/кадр, на localhost это memcpy-скорость; сжатие жгло бы CPU гостя и хоста ради экономии несуществующей сети. CopyRect убирает пиксели при перемещениях окон | CPU при скролле/драге |
| `lossy=off,non-adaptive=on` у VNC QEMU | Engine.swift | Сервер не уходит в JPEG-адаптацию; картинка без артефактов, кодирование предсказуемо | Чёткость текста |
| `max_outputs=1` у virtio-gpu | Engine.swift | Один выход: гость не сканирует лишние дисплеи | — |
| Разрешение 1280x720, Игры 960x540 | VMConfig/Engine | 0,92 / 0,52 Мпикс: меньше рендерить гостю, копировать VNC и заливать в текстуру | FPS в игре |
| Integer scaling опция | MetalDisplayView/Settings | Целый коэффициент пикселей, чёткость как в RetroArch; цена — чёрные поля | Визуально |
| Dirty-тайлы 64×64 × union × выбор по байтам | Core/core.cpp, VNCClient.withUploadRegions, MetalDisplayView | Диагональные изменения не заливают весь union: тайлы сливаются в прямоугольники, план выбирается по цене копий+вызовов replace; замер объёма 3600→36 КБ в хост-тестах | Instruments при курсоре+часах XFCE |
| DesktopSize (-223) | VNCClient | Гость меняет разрешение — буфер и текстура пересоздаются, кадр не портится | xrandr в госте |
| XFCE без композитинга, vblank_mode=0, LIBGL_ALWAYS_SOFTWARE=1 | SetupScript | Нет композитированных кадров и гостевого vsync-ожидания поверх нашего pacing | Отзывчивость окон |

### Украденные технологии конкурентов

Идеи и приёмы — да; чужой код не копировался, всё написано
своё. Лицензионно чувствительное (Venus/VirGL стек) — только
через upstream-сборку UTM с атрибуцией, см. ATTRIBUTION.md.

| Технология | Откуда | Применили? | Почему |
|---|---|---|---|
| Metal-рендер дисплея | UTM, Dolphin | Да, свой MTKView+шейдер | GPU-масштаб, ноль аллокаций на кадр, draw-on-demand |
| Frame pacing + integer scaling | RetroArch, PPSSPP | Да | 60/30 авто по JIT, целый масштаб опцией |
| Quick Menu/HUD поверх экрана | RetroArch, Vectras | Да, раньше | Пауза/снапшот/скриншот/JIT-статус в один тап |
| Режимы мыши touch/trackpad, drag-индикатор | Screens, bVNC, Termux:X11 | Да, раньше | Удобство ввода без изменения движка |
| Venus/VirGL + MoltenVK (GPU гостя) | ish-AOK, UTM | Нет, spike | Десятки МБ стека Mesa/Vulkan, нужны гостевой драйвер+QEMU+MoltenVK все три; решение только по замеру FPS на iPhone в отдельной ветке сборки |
| SPICE вместо VNC | UTM | Нет | SPICE силён на сети (сжатие, аудио, USB); на loopback Raw VNC быстрее и в разы легче по коду/размеру. Аудио/USB у нас вырезаны осознанно |
| Оверлеи управления для игр | Winlator, Dolphin | Частично | KeyRow+Quick Menu есть; полноценный редактор кнопок — в марафон, после проверки базового пути на железе |
| Шейдеры (CRT/сканлайны) | RetroArch | Нет | Жгут GPU/CPU ради картинки; nearest-neighbour уже даёт чёткий пиксель. Вернуться только как опция при свободном бюджете кадра |
| ZRLE/Tight/JPEG кодирование | VNC-клиенты | Нет | Сжатие ради сети; на localhost Raw дешевле по CPU с обеих сторон |

3D: лёгкие 2D-игры и эмуляторы — реальная цель профиля
«Игры» (4 ядра, 1,5 ГБ, tb-size 512 МБ, 960x540). Тяжёлый 3D
под программным рендером и TCG честно не обещаем: CPU гостя в
разы медленнее натива, и никакой рендер-путь это не компенсирует.

## Тепловой баланс: холодно = производительно

Цель — sustained-производительность на ватт, а не пик на минуту:
перегрев режет частоту CPU и скорость самого JIT. Губернатор режет
FPS до троттлинга (холодно 60, тёплое 45, горячее 20, перегрев 10,
без JIT 30, простой 5), тепловой план запуска урезает ядра/tb-size/
разрешение при тепле, энергосбережении, низкой батарее и без JIT.
Полная таблица и логика — в [JIT.md](JIT.md#тепловой-профиль-холодно--производительно).

## Что нельзя проверить без Mac/iPhone

- Размер и время сборки IPA, configure-флаги плана А.
- Реальный FPS XFCE/игр, оптимум tb-size, время загрузки.
- Работа zram-init, autologin и diskless-персистентности на железе.
- JIT-активация через SideStore/StikDebug на iPhone 16.

Источники по потолку и потерям: UTM discussions #4398/#4442
(Hypervisor только M1 iPad + TrollStore/джейлбрейк, старые iOS);
Podroid docs performance page (TCG ~2–5× скалярно, замеры
2–4× против нативного бэкенда на телефоне).


Комбо-технологии и максимальные компромиссы: см. [COMBO.md](COMBO.md).
