# Appcircle — параллельный Mac CI для LinovaVM.ipa

Appcircle не читает конфиг из репозитория сам: build profile,
configuration и workflow создаются в его веб-интерфейсе (workflow и
configuration можно загрузить YAML-файлом, скачанным из самого
Appcircle). Поэтому здесь инструкция, а не `appcircle.yml`.

Бесплатный Starter: 20 сборок в месяц, максимум 30 минут на сборку,
1 сборка одновременно. Честно: 30 минут мало для сборки движка из
исходников (план А) — на Appcircle реально только быстрый вариант
`ENGINE=extract` (готовые фреймворки из UTM SE). Аккаунт нужен твой,
вход через GitHub.

## Подключение в 3 шага

1. Зайди на appcircle.io → вход через GitHub, разреши доступ к
   репозиторию `YoriiPy/alpine-vm-ios`.
2. **Build → New profile**: имя LinovaVM, OS iOS, подключи репозиторий,
   ветка `main`. В configuration выбери самый новый стек с Xcode 26
   (нужен iOS 26 SDK для Liquid Glass).
3. В **Workflows** замени шаги на один **Custom Script** с содержимым
   ниже и запусти сборку. Готовый `LinovaVM.ipa` забери из артефактов
   сборки (output).

## Custom Script шаг

```bash
#!/usr/bin/env bash
set -euo pipefail
cd "$AC_REPOSITORY_DIR"
ENGINE=extract bash scripts/ci-build-ipa.sh
cp LinovaVM.ipa "$AC_OUTPUT_DIR/LinovaVM.ipa"
```

Скрипт сам проверит iOS 26 SDK и упадёт сразу с понятной причиной,
если стек Appcircle старый.
