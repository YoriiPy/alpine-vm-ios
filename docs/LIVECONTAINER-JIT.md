# LiveContainer + JIT: почему QEMU вылетает при запуске

Исследование 2026-12-12 по документации LiveContainer, StikJIT,
UTM и отчётам LinovaVM на iPhone 16 / iOS 27.2.

## Причина

iPhone 16 на iOS 27.2 — режим TXM/SPTM. Одного attach отладчика
мало: каждый исполняемый регион QEMU должен быть подготовлен через
debug-соединение до первого исполнения. QEMU форка UTM делает это
legacy-протоколом: `brk #0x69` в `tcg/region.c`, адрес RX-зеркала
в x0, длина в x1. Слушать этот brk должен скрипт StikDebug
`legacy.js`. Universal-протокол — другой: `brk #0xf00d`, команда
в x16. Наш движок двухпротокольный, но живой скрипт всё равно
обязателен.

На видео Гасана в LiveContainer: Launch with JIT включён, а
**JIT Launch Script: No file selected**. Скрипт не выбран —
StikDebug может приаттачиться, P_TRACED и CS_DEBUGGED будут
живыми, но никто не слушает brk. Первый же brk при аллокации
code-gen буфера внутри qemu_init убивает процесс. Это объясняет
JIT-вылеты при живых флагах и туннеле 10.7.*: флаги не доказывают,
что скрипт выбран, правильный и ещё слушает.

TCI-вылеты были отдельной причиной: без `split-wx=off`
интерпретатор шёл в RX/vmremap путь iOS 26 и умирал error_fatal
без отладчика. Починено в 1.5.20. Чистая «Ошибка запуска» 1.5.21 —
guard длины пути сокета в LiveContainer. Починено в 1.5.22.
Адаптация путей/памяти/бандла LiveContainer — 1.5.23.

## Точный порядок

1. StikDebug: pairing file импортирован, Silent Audio и
   Always Run Scripts включены, статус TXM.
2. LiveContainer → Settings → JIT → JIT Enabler: StikDebug.
   JIT для самого LiveContainer заранее не включать.
3. LinovaVM в LiveContainer: private, не shared.
   Settings: Launch with JIT вкл, Use LiveContainer's
   Bundle ID вкл, JIT Launch Script = legacy.js из
   On My iPhone → StikDebug → scripts. Не No file selected.
   После обновления IPA перепроверить: назначение может слететь.
4. Образ скачивать под обычным VPN, затем его выключить:
   iOS держит один VPN. Включить LocalDevVPN, не закрывать
   StikDebug и LocalDevVPN до загрузки гостя.
5. Запуск кнопкой Run из LiveContainer. После полного закрытия
   приложения JIT пропадает, запуск повторяется тем же путём.
6. Без JIT: TCI запускается без StikDebug и VPN, медленно.

Версионная оговорка: новые StikDebug 3.3.x переходят с
LocalDevVPN на sing-box MT Loopback. Следовать инструкции
установленной версии, пути не смешивать.

## Что код уже проверяет

Гейт JIT: P_TRACED + CS_DEBUGGED + живой туннель 10.7.*,
окно стабильности 1,2 с, финальный гейт Engine перед qemu_init,
предохранитель после скриптового краша уходит в TCI, честный
статус про legacy.js. Имя скрипта из процесса не видно —
No file selected кодом не отличить от живого legacy.js,
поэтому статус никогда не обещает JIT наверняка.

## Источники

- LiveContainer JIT Support: https://livecontainer.github.io/docs/guides/jit-support
- StikJIT INTEGRATION: https://github.com/stikdebug/stikjit/blob/HEAD/INTEGRATION.md
- UTM iOS 26 JIT workaround brk #0x69: https://github.com/utmapp/utm/commit/678534e6a57e73656bf9a44f2e0189bdaa71a7c6
- SideStore JIT/StikDebug: https://github.com/sidestore/sidestore-docs/blob/HEAD/docs/advanced/jit.mdx
- LiveContainer iOS 26 JIT walkthrough: https://docvault.celloserenity.dev/walkthroughs/LiveContainer-iOS-26-JIT/stikdebug
- StikDebug README: https://github.com/StikDebug/StikDebug
