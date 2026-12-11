# Звук гостя

Качественный звук из Alpine на динамик iPhone без SPICE и без
macOS-only бэкендов.

## Путь звука

```
приложение в госте (ALSA / PipeWire)
  → virtio-sound-pci (драйвер snd_virtio из modloop)
  → микшер QEMU (fixed 48 кГц, стерео, s16)
  → audiodev wav, path=<FIFO в tmp>
  → GuestAudio.swift: чтение FIFO, джиттер-буфер 120 мс
  → AVAudioEngine / AVAudioPlayerNode → динамик iPhone
```

PCM без сжатия и без ресемплинга: 48 кГц — родная частота
вывода iPhone, гость отдаёт сразу её.

## Почему не CoreAudio и не SPICE

- QEMU `coreaudio` audiodev — только macOS (AudioDevice API на
  iOS нет), `--enable-coreaudio` в iOS-сборке не соберётся.
- UTM идёт через SPICE audio (spice-server + spice-client).
  У нас SPICE вырезан ради размера и VNC; возвращать его ради
  звука — мегабайты и сложность.
- QEMU `wav` audiodev компилируется всегда, зависимостей не
  требует, сам держит реальное время (RateCtl) и пишет чистый
  PCM. FIFO вместо файла превращает его в поток.

## Параметры

- `-audiodev wav,id=snd0,path=…,timer-period=5000,`
  `out.fixed-settings=on,out.frequency=48000,out.channels=2,`
  `out.format=s16,out.buffer-len=40000`
- `-device virtio-sound-pci,audiodev=snd0`
- Хост: AVAudioSession `.playback` + mixWithOthers,
  preferredSampleRate 48000, IO buffer 10 мс, чанки 20 мс,
  предбуфер 6 чанков, потолок очереди 24 чанка (480 мс) —
  дальше дроп, а не рост задержки.
- Оценка задержки: stdio-буфер QEMU ~40 мс + джиттер 120 мс +
  IO 10 мс ≈ **170 мс**. Музыка/видео/игры — ок, музыкальный
  инструмент — нет.

## Гость

- Первая установка ставит `alsa-utils alsa-lib`, пользователь
  в группе `audio`, `snd_virtio` подгружается из modloop.
- Пресет «Медиа и картинки» добавляет PipeWire + WirePlumber +
  pipewire-pulse с автозапуском в XFCE — звук у десктопных
  приложений, браузера, игр.
- Проверка в госте: `aplay -l`, `speaker-test -t sine -f 440 -c 2`.

## Честные ограничения

- Только вывод, микрофона нет (wav audiodev — playback only).
- Тоггл применяется при запуске VM, на лету карту не добавить.
- Если FIFO/AVAudioEngine не поднялись, гость стартует без
  звуковой карты, статус пишется в консоль (не молча).
- На живом iPhone ещё не проверено: первый тест — тоггл вкл,
  перезапуск приложения, запуск Linux, `speaker-test`.
- План Б (extract UTM SE): wav audiodev в том движке тоже есть,
  звук должен работать и без JIT, просто гость медленнее.
