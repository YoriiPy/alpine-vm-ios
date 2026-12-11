# Звук гостя

Максимально качественный и быстрый звук из Alpine на динамик
iPhone без SPICE и без macOS-only бэкендов.

## Путь звука

```
приложение в госте (ALSA / PipeWire, quantum 256 ≈ 5 мс)
  → virtio-sound-pci (драйвер snd_virtio из modloop)
  → микшер QEMU (fixed 48 кГц, стерео, s16)
  → audiodev wav, path=<FIFO в tmp>, timer 1 мс, buffer 10 мс
  → GuestAudio.swift: poll-чтение FIFO, поток userInteractive
  → lock-free SPSC-кольцо в C++ ядре (core_audio_*)
  → AVAudioSourceNode render-колбэк → динамик iPhone
```

PCM без сжатия и без ресемплинга: 48 кГц — родная частота
вывода iPhone, гость отдаёт сразу её. Конверсия s16→float32 —
NEON (vld2 deinterleave + vcvt) в ядре, точный масштаб 1/32768.

## Почему не CoreAudio и не SPICE

- QEMU `coreaudio` audiodev — только macOS (AudioDevice API на
  iOS нет), `--enable-coreaudio` в iOS-сборке не соберётся.
- UTM идёт через SPICE audio (spice-server + spice-client).
  У нас SPICE вырезан ради размера и VNC; возвращать его ради
  звука — мегабайты и сложность.
- QEMU `wav` audiodev компилируется всегда, зависимостей не
  требует, сам держит реальное время (RateCtl) и пишет чистый
  PCM. FIFO вместо файла превращает его в поток.

## Параметры и задержка

До (первая версия): чанки 20 мс в AVAudioPlayerNode, предбуфер
6 чанков = 120 мс, потолок очереди 480 мс, IO-буфер 10 мс,
QEMU timer 5 мс / buffer-length 40 мс, PipeWire quantum 1024
(~21 мс), poll через sleep 5 мс. Итого ≈ **170 мс**.

Сейчас:

- `-audiodev wav,id=snd0,path=…,timer-period=1000,`
  `out.fixed-settings=on,out.frequency=48000,out.channels=2,`
  `out.format=s16,out.buffer-length=10000`
  (timer-period и buffer-length — микросекунды: 1 мс и 10 мс).
- `-device virtio-sound-pci,audiodev=snd0`
- Хост: AVAudioSession `.playback` + mixWithOthers,
  preferredSampleRate 48000, запрос IO-буфера 3 мс (факт
  пишется в консоль при старте вместе с outputLatency).
- Кольцо: хранение 16384 кадра (341 мс) под всплески,
  адаптивная цель — пол 1200 кадров (25 мс), underrun поднимает
  цель на 5 мс (потолок 80 мс) и пере-праймит тишиной вместо
  треска, стабильная секунда без underrun опускает цель обратно
  на 5 мс, заполнение выше цели+30 мс ресинкается пропуском
  устаревшего звука вместо накопления задержки. Render-путь:
  без локов, без аллокаций, без Objective-C.
- Читатель FIFO: `poll()` вместо sleep, QoS userInteractive,
  приоритет потока 1.0, кадры не режутся на границах чтения.
- Гость PipeWire: `default.clock.rate = 48000`,
  `default.clock.quantum = 256` (~5 мс вместо ~21 мс),
  min 128 / max 512 — drop-in в пресете «Медиа и картинки».

Оценка задержки сейчас: период гостя ~5 мс (PipeWire; прямой
ALSA зависит от приложения) + QEMU buffer-length 10 мс + timer
1 мс + stdio/FIFO-всплески до ~20 мс + цель кольца 25 мс +
IO ~3–5 мс ≈ **45–70 мс** типично. Честный пол: stdio-буферизацию
wav-бэкенда QEMU снаружи не настроить — это оставшийся крупный
член. Bluetooth-наушники добавят свою задержку поверх.

## Гость

- Первая установка ставит `alsa-utils alsa-lib`, пользователь
  в группе `audio`, `snd_virtio` подгружается из modloop.
- Пресет «Медиа и картинки» добавляет PipeWire + WirePlumber +
  pipewire-pulse с автозапуском в XFCE и drop-in выше — звук у
  десктопных приложений, браузера, игр.
- Проверка в госте: `aplay -l`, `speaker-test -t sine -f 440 -c 2`.

## Честные ограничения

- Только вывод, микрофона нет (wav audiodev — playback only).
- Тоггл применяется при запуске VM, на лету карту не добавить.
- Если FIFO/AVAudioEngine не поднялись, гость стартует без
  звуковой карты, статус пишется в консоль (не молча).
- На живом iPhone ещё не проверено: первый тест — тоггл вкл,
  перезапуск приложения, запуск Linux, `speaker-test`, сверить
  фактический IO-буфер из консоли с оценкой выше.
- План Б (extract UTM SE): wav audiodev в том движке тоже есть,
  звук должен работать и без JIT, просто гость медленнее.
