# Аппаратная графика гостя (GPU spike)

Статус: **эксперимент, по умолчанию выключен.** Тоггл «Аппаратная
графика гостя» в настройках; программный путь (llvmpipe/Lavapipe)
остаётся стандартным и единственным в минимальной сборке.
Включение требует отдельной сборки движка `engine=gpu` в CI
(scripts/build-engine-gpu.sh). На обычном движке QEMU откажет
устройству virtio-gpu-gl-pci и гость не запустится — UI об этом
честно предупреждает.

## Архитектура: три пути

### 1. Программный (сейчас, default)
Гость Mesa llvmpipe (OpenGL) + Lavapipe (Vulkan) считает каждый
пиксель на эмулируемом CPU (TCG+JIT). Работает везде, греет,
потолок — лёгкое 3D. Презентация кадра уже аппаратная: Metal,
dirty-тайлы, губернатор FPS.

### 2. VirGL OpenGL (путь UTM на iOS)
```
гость Mesa virgl (Gallium) → virtio-gpu → QEMU →
virglrenderer (vrend) → ANGLE (Metal/EAGL backend) → Metal
```
UTM именно так делает GPU на iOS: virglrenderer декодирует
Gallium-команды гостя в host OpenGL, ANGLE переводит GLES в
Metal, QEMU рисует в IOSurface, CocoaSpice показывает её Metal'ом.
Venus и MoltenVK в UTM не задействованы (их Graphics.md помечает
их future work). ANGLE Metal backend ограничен GLES 3.0-классом;
ANGLE поверх Vulkan/MoltenVK даёт GLES 3.1+compute, но требует
патчей загрузки MoltenVK.framework напрямую (loader на iOS не
работает без ICD-манифеста) — это делают новые iOS-проекты.

### 3. Venus Vulkan (целевой для Vulkan-игр)
```
гость Mesa Venus → virtio-gpu capset venus → virglrenderer →
MoltenVK (Vulkan→Metal, portability subset) → Metal
OpenGL гостя при этом: Zink поверх Venus.
```
QEMU: `-device virtio-gpu-gl,hostmem=512M,blob=true,venus=true`
(у нас hostmem 512M вместо серверных 4–8G: окно, не аллокация;
телефону хватит на 960×540 текстуры, замер подтвердит).
Требования: virglrenderer ≥1.0, гость kernel ≥5.16 и Mesa ≥24.2
(Alpine 3.21 подходит), пакет `mesa-vulkan-virtio` в госте
(добавлен в пресет «Лёгкое 3D» вместе с vulkan-tools и
лаунчером `alpine-gpu3d`).
Главный риск: Venus renderer ждёт от host Vulkan
VK_KHR_external_memory_fd / dma-buf и host-visible blob-память;
MoltenVK — portability subset без geometry shaders и части
external-memory. На macOS связка Venus→MoltenVK работает у
libkrun/krunkit и новых проектов, на iOS это spike с замером,
а не гарантия. KosmicKrisp (Mesa Vulkan-on-Metal) полнее, но
macOS 26+/Metal 4 и без iOS — для iPhone пока MoltenVK.

## Наше комбо (своя технология поверх чужих слоёв)

**Губернатор × динамическое разрешение × dirty-тайлы × GPU:**
- Аппаратный рендер снимает пиксельную работу с JIT-CPU →
  меньше нагрев → губернатор дольше держит высокий FPS-кап.
- Динамическое разрешение (лестница до 640×360) режет уже не
  CPU-пиксели, а GPU-филлрейт и трафик команд — тот же механизм,
  вторая выгода.
- Dirty-тайлы презентации: при аппаратном scanout цель —
  IOSurface без readback; пока презентация через VNC, тайлы
  режут копии кадра как раньше.
- Тепловой план запуска: горячее устройство не получает GPU-
  профиль на максимуме — sustained FPS важнее пика.
- Фолбэк честный: тоггл выключен = программный путь; GPU-сборка
  упала = IPA без ускорения, а не сломанный IPA (CI gpu без
  молчаливого fallback на extract).

## Честные ожидания (оценка по механизму, не замер)
- XFCE/композитинг: плавно, CPU разгружен.
- Minetest/SuperTuxKart/Xonotic Low 854×480–960×540: играбельно
  при рабочем VirGL/Venus, десятки FPS.
- Paint the Town Red класс: GPU перестаёт быть главным
  блокером, остаются x86_64-бинарь (нужен Box64/FEX в
  glibc-контейнере) и физика вокселей на TCG+JIT. Оценка после
  обоих spike: низкие десятки FPS на Low 854×480 в лёгких
  сценах, просадки в разрушениях. Не обещаем до замера.

## Что нужно для включения
1. CI: Actions → Build IPA → engine=gpu (дольше, IPA больше:
   virglrenderer+epoxy+ANGLE+MoltenVK+vulkan loader).
2. Установить IPA, в настройках включить тоггл аппаратной графики.
3. В госте пресет «Лёгкое 3D», проверка:
   `alpine-gpu3d glxinfo -B | grep -i renderer`,
   `vulkaninfo --summary | grep -i deviceName`.
   VirGL/Venus в строках = ускорение живо; llvmpipe/Lavapipe =
   фолбэк, смотреть журнал аварий и лог QEMU.
4. Замер: measuredFPS HUD + температура за 10 минут игры,
   сравнить с программным путём на том же разрешении.

## Очередь spike
1. Сборка engine=gpu в CI, размер IPA, линковка @rpath.
2. Scanout без VNC-readback: IOSurface из QEMU/ANGLE напрямую
   в MetalDisplayView (как CocoaSpice у UTM).
3. ANGLE Vulkan backend поверх MoltenVK vs Metal backend: GLES
   уровень и FPS замером.
4. Venus external-memory на MoltenVK iOS: работает/патчи/отказ.
5. Box64/FEX glibc-контейнер — только после живого GPU.

## Источники (изучено в этом проходе: 27)
QEMU virtio-gpu docs; Mesa Venus docs; Mesa virgl/zink;
UTM Graphics.md и build_dependencies pipeline; virglrenderer
meson/license (MIT, -Dvenus); MoltenVK README/license
(Apache-2.0, portability subset, deprecation/KosmicKrisp);
ANGLE Metal/Vulkan backends и iOS MoltenVK loading patches;
Alpine package index (mesa-vulkan-virtio aarch64);
libkrun/krunkit Venus→MoltenVK macOS; crate-ios GPU stack
(virglrenderer+ANGLE+MoltenVK на iPhone); LinPad Venus→Metal;
LinuxRunner Venus/KosmicKrisp/Zink и Blender FPS; limina
virgl-zink-KosmicKrisp spike; SwiftVM QEMU+virgl+ANGLE;
IOSurface/Metal shared texture; Proxmox virtio-vga-gl
blob/venus параметры; OpenEmbedded virglrenderer recipe.
Полные URL — в истории сессии; ключевые:
- https://qemu.readthedocs.io/en/master/system/devices/virtio/virtio-gpu.html
- https://docs.mesa3d.org/drivers/venus.html
- https://github.com/KhronosGroup/MoltenVK/
- https://raw.githubusercontent.com/Akshath-Nagulapally/UTM/main/Documentation/Graphics.md
