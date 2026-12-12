# Низкоуровневая оптимизация (гайд Grok, 2026-12-12)

Принцип: ассемблер только там, где он реально бьёт интринсики
(`prfm`, `crc32*`); пиксели — NEON-интринсики + memcpy, clang сам
эмитит оптимальные ld1/st1. Всё покадровое — в `LinovaVM/Core`
(C++17, `-O3 -fno-exceptions -fno-rtti -march=armv8-a+crc+simd`).

## Что внедрено по гайду

- **Blit**: prefetch чтения на 2 строки вперёд + `prfm pstl1keep`
  (prefetch записи) на следующую строку назначения; разворот
  `copy_row` на 128 байт (две независимые группы ld1/st1) для
  средних строк 64–256 байт.
- **Аудио**: разворот s16→float конвертации на 16 фреймов (две
  независимые группы vld2/vcvt) перед 8-фреймовым циклом.
- **Счётчики производительности** `core_perf_stats()`: вызовы и
  байты blit/CopyRect, вызовы/фреймы audio render, dirty-add.
  Один relaxed fetch_add на вызов API, не на строку/семпл.
  Swift может поллить ~1/с для диагностики без Instruments.
- **Микро-бенчмарки**: `core_tests --bench` (blit full/partial,
  copy_rect scroll, dirty_runs, audio_render, crc32c), ns/op,
  чтобы регрессии горячих путей были видны до устройства.

## Зависимости

QEMU и его glib/pixman убрать нельзя — это движок; в
`scripts/build-engine.sh` уже агрессивно вырезано всё вне
ARM64+VNC+virtio (десятки `--disable-*`: gtk, cocoa, hvf, kvm,
spice, usb, block-форматы и т.д.). Сторонних Swift-фреймворков
в горячих путях нет; VNC-клиент, рендер, аудио, ввод — свои.

## Честно не сделано (нужно устройство)

- `-mcpu=apple-a15/a16` и LTO для core: A/B только на iPhone,
  вслепую может ухудшить; project.yml сейчас в параллельной
  работе LaunchDecider.
- Ручной asm сверх prfm/crc32 (stnp non-temporal stores, ручной
  unroll 128+ байт): только после профилирования на устройстве,
  гайд прямо запрещает asm ради asm.
- Swift-обвязка `core_perf_stats` в UI диагностики — следующий
  шаг, ABI уже готов и протестирован на хосте.

## Проверка

`core_tests` зелёные, включая `test_perf_counters`; `--bench`
работает на хосте (цифры относительные, x86 без NEON-путей).
NEON/asm ветки на хосте не компилируются — проверка в CI/iPhone.
