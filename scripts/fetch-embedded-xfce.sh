#!/usr/bin/env bash
# Встроить XFCE и всё необходимое в IPA (1.5.91): предсобранный
# диск с apkovl + локальными репозиториями main/community
# (все .apk замыкания world + backend-набора) кладётся в
# LinovaVM/Resources/embedded-xfce-disk.img, CI копирует его в
# корень бандла. Первый запуск ничего не качает: гость ставит
# рабочий стол изнутри приложения и сам его запускает.
# Провал сборки образа = провал CI: молча шипить IPA без
# встроенного XFCE значит вернуть сетевую установку.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/embedded_xfce.py
ls -lh LinovaVM/Resources/embedded-xfce-disk.img \
       LinovaVM/Resources/embedded-xfce-manifest.json
