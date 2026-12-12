# LinovaVM Special Edition — свои технологии, минимум зависимостей

Цель Гасана (2026-12-12): после доработки текущей версии — спец-версия,
где максимум заменено своим низкоуровневым: C/C++/ARM64 asm/NEON,
кастомизированное ядро под ARM, технологии лучше обычных за счёт
специализации под задачи LinovaVM, а не универсальности.

## Честные границы

- QEMU (TCG/JIT/TCI) свой с нуля не пишем: это годы работы, а ассемблер
  не ускоряет саму эмуляцию CPU сверх TCG+JIT. Зависимость от QEMU/UTM
  уменьшаем обрезкой сборки и своими устройствами/транспортами вокруг.
- SwiftUI/UIKit/Metal — системные, их не заменить и не нужно: UI не
  горячий путь. Заменяем то, что работает per-byte/per-pixel/per-event.
- Каждая замена: сначала host-тесты + замер/механизм, потом подключение,
  старая ветка остаётся fallback до проверки на iPhone.

## Инвентарь зависимостей сейчас

Движок (Frameworks/): qemu x2, glib/gio/gobject, pixman, slirp,
spice-server, virglrenderer, epoxy, vulkan, gstreamer, opus, jpeg,
zstd, crypto/ssl, ffi, iconv, intl. Системные Swift: Foundation,
SwiftUI, UIKit, MetalKit, AVFoundation, GameController, ReplayKit,
CryptoKit, TipKit, Combine, Photos, AppIntents.

## Этапы

1. **LinovaKernel (начато)**: `LinovaVM/Core/kernel.{h,cpp}` — арена,
   хэш, base64, UTF-8, memmem. Дальше: свой JSON-парсер конфига,
   свой RFB-декодер целиком в C++, свой serial-парсер маркеров,
   NEON-конверсии пикселей/аудио, CRC/хэши снапшотов.
2. **Транспорт без VNC-стека QEMU**: свой virtio-gpu/framebuffer канал
   гость↔хост (shared memory ring), свой ввод, свой звук — убирает
   spice/pixman из горячего пути, кадр без кодирования.
3. **Сеть своя**: user-net на своих сокетах вместо slirp, только
   нужные порты (SSH, code-server), без универсального NAT-стека.
4. **Обрезка движка**: QEMU только aarch64-softmmu + нужные устройства,
   без gstreamer/spice/virgl в базовой сборке; GPU — отдельный модуль.
5. **Гость свой**: кастомное Alpine-ядро под virt-машину LinovaVM
   (только нужные драйверы virtio), свой init, XFCE-профиль.
6. **ИИ в C++**: LocalAI/AutoPilot/CrashDoctor горячие части в ядро,
   Swift только чат-UI.

## Статус

- Этап 1 начат: kernel stage 1 + host-тесты, в приложение пока не
  подключён (аддитивно, текущая версия не может сломаться).
