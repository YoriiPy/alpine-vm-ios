# Архитектура LinovaVM

## Карта проекта

```
alpine-vm-ios/
├── LinovaVM/               приложение (SwiftUI, iOS 17+, Liquid Glass на iOS 26)
│   ├── App/                точка входа: LinovaVMApp
│   ├── Views/              экраны и компоненты интерфейса
│   ├── Services/           логика: движок, VNC, губернатор, хранилища
│   ├── Models/             конфигурация и профили (VMConfig)
│   ├── Core/               низкоуровневое ядро C++17 + NEON/ARM64 asm
│   ├── Bridge/             bridging header к QEMU и ядру
│   └── Resources/          иконка, entitlements, генерируемый Info.plist
├── docs/                   документация (оглавление: docs/README.md)
├── scripts/                сборка/извлечение движка QEMU
├── tests/                  хост-тесты ядра C++
├── .github/workflows/      CI: сборка IPA на GitHub Actions
├── codemagic.yaml          запасной CI: та же сборка на Codemagic
├── project.yml             XcodeGen: таргет, фреймворки, настройки
├── README.md               обзор и пошаговая сборка без Мака
└── CHANGELOG.md            история версий
```

## Слои и зависимости

Зависимости направлены только вниз: верхний слой знает о нижнем,
нижний о верхнем — никогда.

```
Views ──▶ Services ──▶ Models
  │           │
  │           ├──▶ Core (C++: копии пикселей, тайлы, ввод, CRC)
  │           └──▶ Bridge ──▶ QEMU framework (движок, собирается CI)
  └────▶ Models
```

- **App** — только точка входа и сцена.
- **Views** — SwiftUI: главный экран, дисплей (Metal), настройки,
  Quick Menu, онбординг, инбокс, медиатека, уроки, командная палитра.
  Liquid Glass через `glassEffect` на iOS 26, фолбэк на материал ниже.
- **Services** — вся логика без интерфейса:
  - `VMController` — оркестратор жизненного цикла VM, снапшоты, пресеты;
    только исполняет вердикты, сам решений о запуске не принимает;
  - `LaunchDecider` — единая точка решения запуска (Grok, 1.5.32):
    чистая функция входы → `.jit` / `.tci` / `.wait` / `.error`;
    `TunnelMonitor` — один снимок туннель+отладчик+возраст на решение;
    `ResourcePlanner` — один конвейер ресурсов запуска
    governor → AutoPilot → safe → TCI → лестница крашей → fitMemory
    (порядок стережёт doctor-контракт `resource-planner-order`);
  - `Engine` — аргументы QEMU и запуск движка один раз на процесс;
  - `VNCClient` — RFB-клиент: Raw+CopyRect, ввод, буфер обмена;
  - `DeviceGovernor` — FPS/разрешение по JIT, теплу и батарее;
  - `JITManager` — честная проба MAP_JIT и статус;
  - `ImageStore`, `InboxStore`, `LocalHistoryStore`, `UsageStats`,
    `Stability`, `SetupScript`, `AppIntents`.
- **Models** — `VMConfig`: профили оптимизации, детальные настройки,
  persisted через `decodeIfPresent` (старые конфиги совместимы).
- **Core** — C++17, -O3, без исключений/RTTI. Горячие пути кадра и
  ввода; ручной ARM64-ассемблер только там, где компилятор не выдаёт
  нужную инструкцию (prefetch, CRC32C, подсчёт тайлов).
- **Bridge** — объявления `qemu_init`/`qemu_main_loop`/`qemu_cleanup`
  линкованного JIT-движка и импорт `core.h`. Второй, TCI-движок
  (`qemu-tci-aarch64-softmmu.framework`, embed-only, `link: false`)
  экспортирует те же символы и потому не линкуется: Engine
  dlopen-ит его (RTLD_LOCAL|RTLD_FIRST) и берёт точки входа
  через dlsym, как UTM QEMULauncher. Выбор движка при запуске:
  отладчик+туннель живые → JIT, иначе TCI. Управление гостем
  (пауза, выключение) — через QMP-сокет, а не через
  неэкспортируемые символы QEMU.

## Поток кадра

```
Alpine XFCE ─▶ virtio-gpu ─▶ VNC-сервер QEMU (localhost)
  ─▶ VNCClient (Raw+CopyRect, капы размеров до аллокации)
  ─▶ Core: blit/CopyRect NEON, dirty-тайлы 64×64
  ─▶ MetalDisplayView: переиспользуемая текстура, частичная загрузка
  ─▶ экран iPhone (frame pacing по губернатору)
```

Ввод идёт обратно: касания/клавиатура ─▶ батчи RFB-сообщений из
ядра одним write ─▶ VNC ─▶ гость. Serial-консоль — вспомогательная
полоса под графическим экраном, не главный режим.

## Поток запуска

1. Проверка перед стартом (`Stability`): место, целостность диска,
   память гостя+JIT против доступной.
2. Губернатор строит тепловой план: ядра, JIT-кэш, FPS, разрешение.
3. `Engine` собирает аргументы QEMU: прямая загрузка ядра Alpine
   aarch64, diskless-режим, modloop вторым диском, virtio-gpu,
   slirp-сеть с пробросом SSH, VNC и QMP на localhost.
4. QEMU стартует один раз на процесс приложения (как в UTM);
   повторный запуск Linux требует перезапуска приложения.
5. Первая установка XFCE — кнопкой `SetupScript`: пакеты в кэш,
   apkovl на диске; дальше рабочий стол поднимается сам и состояние
   сохраняется между запусками.

## Движок и сборка

QEMU обрезан до одного ARM64-гостя. План А — сборка из исходников
форка UTM (`scripts/build-engine.sh`), план Б — извлечение готовых
фреймворков из UTM SE (`scripts/fetch-engine.sh`), GPU-план —
экспериментальный VirGL/Venus (`scripts/build-engine-gpu.sh`,
по умолчанию выключен, см. [GPU.md](GPU.md)). CI синхронизирует
список фреймворков в `project.yml` под фактический набор в
`Frameworks/` перед XcodeGen.
