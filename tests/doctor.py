#!/usr/bin/env python3
"""LinovaVM Doctor — локальный ИИ-инструмент на ПК ассистента.

Честно: не нейросеть, без облака. Взвешенная модель + fault-injection
симуляция + статический аудит Swift-исходников LinovaVM. Сама
симулирует ошибки запуска, ищет уязвимые пути вылета и (с --fix)
устраняет безопасные находки точечными идемпотентными патчами.

Использование:
  doctor.py [project_dir]          # аудит + симуляция, только отчёт
  doctor.py [project_dir] --fix    # + безопасные автоисправления
  doctor.py [project_dir] --json   # машинный отчёт

Поиск уязвимостей параллельный: десятки классов правил (краши,
переполнения, аллокации из внешних длин, пути/удаления, инъекции,
гонки, секреты, неограниченный рост) гоняются по всем файлам
одновременно в пуле потоков, находки дедуплицируются и считаются
по классам — ИИ видит десятки уязвимостей за один проход, а не
по одной.

Код выхода: 0 — чисто, 1 — есть находки уровня error.
"""
import json
import os
import re
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

# ---------- fault-injection симуляция запуска ----------

def simulate_launch():
    """Перебор комбинаций запуска через модель гейтов приложения.

    Модель повторяет CrashDoctor.simulate() в приложении, но шире:
    добавляет живость скрипта StikDebug и состояние батареи/тепла
    как факторы риска, а не гейта. Инвариант: ни одна комбинация
    не должна достигать JIT-движка без живого отладчика и туннеля
    10.7.* — иначе это достижимый краш, а не «пользователь виноват».
    """
    r = {"total": 0, "blocked": 0, "safe_tci": 0, "ok_jit": 0,
         "crash_reachable": [], "risks": []}
    for engine in ("dual", "source", "extract"):
        for traced in (True, False):
            for tunnel in ("10.7.0.2", "other-utun", "none"):
                for force_tci in (False, True):
                    for script_alive in (True, False):
                        r["total"] += 1
                        has_jit = engine != "extract"
                        has_tci = engine != "source"
                        live_jit = (has_jit and traced
                                    and tunnel.startswith("10.7."))
                        mode = "tci" if (force_tci or not live_jit) \
                            and has_tci else "jit"
                        if mode == "tci":
                            r["safe_tci"] += 1
                            continue
                        # JIT-режим: финальный гейт Engine перепроверяет
                        if not traced or not tunnel.startswith("10.7."):
                            r["blocked"] += 1
                            continue
                        if not script_alive:
                            # Скрипт умер/не тот: из процесса не видно,
                            # гейт пропускает, QEMU умирает на brk.
                            r["crash_reachable"].append(
                                f"{engine}/traced/{tunnel}/script-dead")
                            continue
                        r["ok_jit"] += 1
    if r["crash_reachable"]:
        r["risks"].append(
            "скрипт StikDebug умер/не тот при живых P_TRACED+10.7.*: "
            f"{len(r['crash_reachable'])} комбинаций, из процесса не "
            "видно — первый краш не виден, повтор закрывает ИИ-предохранитель")
    return r


# ---------- симуляция действий пользователя ----------

# (действие, класс, файл, маркер-гард в коде, инвариант)
# common — распространённые действия; unreal — максимально
# нереалистичные, но способные повлиять (спам, бомбы, порча).
USER_ACTIONS = [
    ("двойной тап Start", "common", "LinovaVM/Services/VMController.swift",
     "startInProgress", "второй старт не interleaves первый"),
    ("Start во время загрузки образа", "common",
     "LinovaVM/Services/VMController.swift", "imageBusy",
     "образ не качается дважды в одни файлы"),
    ("Stop/Pause/Resume спам", "common",
     "LinovaVM/Services/VMController.swift", "guard state == .running",
     "действия вне running — no-op"),
    ("команда в терминал при остановленной VM", "common",
     "LinovaVM/Services/VMController.swift", "guard state == .running",
     "команда не эхоится в никуда"),
    ("выключение LocalDevVPN при работающем госте", "common",
     "LinovaVM/Services/JITManager.swift", "10.7.",
     "JIT-гость на паузе, не краш на brk"),
    ("чужой VPN вместо LocalDevVPN", "common",
     "LinovaVM/Services/JITManager.swift", "10.7.",
     "other-utun не готовый JIT, уход в TCI"),
    ("снапшот/откат при работающей VM", "common",
     "LinovaVM/Services/VMController.swift", "guard state == .stopped",
     "диск не меняется под гостем"),
    ("вставка огромного буфера обмена", "unreal",
     "LinovaVM/Services/VNCClient.swift", "clipboardCap",
     "ClientCutText ограничен, не аллокация на 100 МБ"),
    ("typeText на миллион символов", "unreal",
     "LinovaVM/Services/VNCClient.swift", "typeTextCap",
     "keysym-буфер ограничен, нет Int32 overflow"),
    ("гость шлёт clipboard-bomb", "unreal",
     "LinovaVM/Services/VNCClient.swift", "1_048_576",
     "ServerCutText не аллоцирует заявленную длину"),
    ("импорт файла больше свободного места", "unreal",
     "LinovaVM/Services/InboxStore.swift", "volumeAvailableCapacity",
     "импорт не забивает диск до нуля"),
    ("имя файла со слэшем/переводом строки в гость", "unreal",
     "LinovaVM/Services/InboxStore.swift", 'contains("\\n")',
     "serial-трансфер не ломается именем"),
    ("конфиг с ядрами 999 / RAM 999999", "unreal",
     "LinovaVM/Models/VMConfig.swift", "func sanitize",
     "sanitize режет ресурсы в безопасный диапазон"),
    ("консоль: гость печатает бесконечно", "unreal",
     "LinovaVM/Services/VMController.swift", "32_000",
     "консольный буфер ограничен хвостом"),
    ("ярлык с второй строкой команды", "unreal",
     "LinovaVM/Services/GuestShortcuts.swift", "newline",
     "одна строка команды, инъекции в serial нет"),
    ("импорт профиля без fileSize / подмена файла", "unreal",
     "LinovaVM/Views/SettingsView.swift", "read(upToCount: 1_000_001)",
     "кап по прочитанным байтам, не по метаданным"),
    ("PNG-бомба в превью снапшота", "unreal",
     "LinovaVM/Views/SettingsView.swift", "read(upToCount: 4_000_001)",
     "превью читается с капом"),
    ("папка movie.mp4 в медиатеке", "unreal",
     "LinovaVM/Views/MediaLibraryView.swift", "isRegularFileKey",
     "папки не медиа, удаление не рекурсивно"),
    ("десятки тысяч файлов в Inbox", "unreal",
     "LinovaVM/Views/MediaLibraryView.swift", "found.count >= 5_000",
     "скан медиатеки с капом"),
    ("импорт видео больше свободного места", "unreal",
     "LinovaVM/Views/MediaLibraryView.swift",
     "volumeAvailableCapacityForImportantUsage",
     "медиаимпорт не забивает диск"),
    ("быстрый повторный тап turbo / смена скина", "common",
     "LinovaVM/Views/PadOverlayView.swift", "turboGeneration",
     "отменённая turbo-задача не отпускает чужое нажатие"),
    ("жест на экране нулевого размера", "unreal",
     "LinovaVM/Views/DisplayView.swift", "size.width > 0",
     "guestPoint без деления на ноль"),
    ("регион VNC вне текстуры Metal", "unreal",
     "LinovaVM/Views/MetalDisplayView.swift", "region.x >= 0",
     "Metal replace только внутри текстуры"),
    ("вставка мегабайт в чат ИИ", "unreal",
     "LinovaVM/Views/AssistantChatView.swift", "prefix(8_000)",
     "ввод чата с капом, история обрезается"),
    ("ИИ читает диск гостя целиком ради 64 КБ", "unreal",
     "LinovaVM/Services/AssistantAccess.swift", "read(upToCount: 65_537)",
     "чтение файла ИИ с капом"),
    ("журнал аварий вырос на гигабайты", "unreal",
     "LinovaVM/Services/Stability.swift", "read(upToCount: 262_144)",
     "журнал читается с капом"),
    ("манифест образа подменён огромным файлом", "unreal",
     "LinovaVM/Services/ImageStore.swift", "read(upToCount: 1_000_001)",
     "манифест с капом"),
    ("редирект загрузки движка на http", "unreal",
     "scripts/fetch-engine.sh", "--proto-redir",
     "только https, таймаут и лимит размера"),
    ("имя фреймворка с newline инжектит YAML", "unreal",
     "scripts/ci-build-ipa.sh", "unsafe framework names",
     "имена фреймворков валидируются перед project.yml"),
    ("повторный старт со звуком после JIT-гейта", "common",
     "LinovaVM/Services/GuestAudio.swift", "engine.detach(node)",
     "один reader/node, нет UAF кольца"),
    ("гость не читает serial, передача файла", "common",
     "LinovaVM/Services/Engine.swift", "sendPendingBytes",
     "write не на main actor, очередь с капом"),
    ("гость печатает бинарь в консоль", "unreal",
     "LinovaVM/Services/Engine.swift", "String(\n                        decoding:",
     "lossy-декод, pending ограничен хвостом"),
    ("write в закрытый сокет QEMU", "common",
     "LinovaVM/Services/Engine.swift", "signal(SIGPIPE, SIG_IGN)",
     "EPIPE вместо SIGPIPE-краша"),
    ("образы, восстанови 1 без подтверждения", "unreal",
     "LinovaVM/Services/AssistantAccess.swift", "Опасное действие:",
     "любой разрушающий глагол подтверждается"),
    ("симлинк Shared/esc вне Documents", "unreal",
     "LinovaVM/Services/AssistantAccess.swift", "resolvingSymlinksInPath",
     "путь ИИ не выходит из Documents"),
    ("вопрос/отрицание исполняет команду", "common",
     "LinovaVM/Services/LocalAssistant.swift", "Ничего не делаю",
     "вопросы и «не» не исполняются"),
    ("NaN отравляет локальный ИИ", "unreal",
     "LinovaVM/Services/LocalAI.swift", "sample.isFinite",
     "не-конечные сэмплы отсекаются"),
    ("ярлык с Ctrl-C в команде", "unreal",
     "LinovaVM/Services/GuestShortcuts.swift", "0x7F",
     "управляющие символы вырезаны"),
    ("TCI без split-wx=off умирает в qemu_init", "common",
     "LinovaVM/Services/Engine.swift", "split-wx=off",
     "интерпретатор не идёт в RX/vmremap путь без отладчика"),
    ("dlopen TCI лениво биндится в JIT-образ", "unreal",
     "LinovaVM/Services/Engine.swift", "RTLD_NOW",
     "символы близнеца биндятся при загрузке, ошибка чистая"),
    ("sshPort из JSON collides с VNC", "unreal",
     "LinovaVM/Models/VMConfig.swift", "5900...5999",
     "sanitize разводит порты"),
]

def simulate_user_actions(root: Path):
    """Каждое действие — проверка, что гард реально в коде.
    Нет гарда = достижимая уязвимость, а не «пользователь сам»."""
    out = {"total": 0, "common": 0, "unreal": 0, "guarded": 0,
           "unguarded": []}
    cache = {}
    for name, kind, rel, marker, invariant in USER_ACTIONS:
        out["total"] += 1
        out[kind] += 1
        if rel not in cache:
            f = root / rel
            cache[rel] = f.read_text(encoding="utf-8",
                                     errors="replace") \
                if f.exists() else ""
        if marker in cache[rel]:
            out["guarded"] += 1
        else:
            out["unguarded"].append(
                f"{name} [{kind}]: нет гарда {marker!r} в {rel} "
                f"— инвариант «{invariant}» не защищён")
    return out

# ---------- статический аудит ----------

# Десятки классов уязвимостей одним проходом. error — почти
# наверняка краш/дыра; warn — кандидат, нужен контекст (ИИ в
# приложении и человек смотрят механизм, а не только regex).
CHECKS = [
    # --- гарантированные краши ---
    ("error", "try!", re.compile(r"\btry!"), "try! — краш вместо ошибки"),
    ("error", "fatalError", re.compile(r"\bfatalError\("), "fatalError в проде"),
    ("error", "preconditionFailure", re.compile(r"\bpreconditionFailure\("),
     "preconditionFailure в проде"),
    ("error", "as!", re.compile(r"\bas!"), "принудительный каст as!"),
    ("warn", "unsafeBitCast", re.compile(r"\bunsafeBitCast\("),
     "unsafeBitCast: тип/размер не проверяются (dlsym — ок)"),
    # --- вероятные краши ---
    ("warn", "force-unwrap", re.compile(r"[A-Za-z0-9_\)\]]!(?![=])"),
     "force-unwrap: проверить, что nil невозможен"),
    ("warn", "first!", re.compile(r"\.first!|\.last!|\.min\(\)!|\.max\(\)!"),
     "first!/last!/min!/max! на возможно пустой коллекции"),
    ("warn", "subscript0", re.compile(r"\[0\]"),
     "прямой индекс [0]: проверить непустоту"),
    ("warn", "removeFirst", re.compile(r"\.removeFirst\(\)"),
     "removeFirst на возможно пустой коллекции — краш"),
    ("warn", "removeLast", re.compile(r"\.removeLast\(\)"),
     "removeLast на возможно пустой коллекции — краш"),
    ("warn", "int-narrow", re.compile(r"\b(?:Int32|UInt32|Int16|UInt16|Int8|UInt8)\("),
     "сужение Int: переполнение = краш, нужен clamping/точно"),
    ("warn", "uint-neg", re.compile(r"\bUInt(?:64)?\([^)]*-"),
     "UInt от возможно отрицательного — краш"),
    ("warn", "div-zero", re.compile(r"/\s*[a-zA-Z_][a-zA-Z0-9_.]*\b(?!\s*==)"),
     "деление на переменную: проверить ноль"),
    ("warn", "mod-zero", re.compile(r"%\s*[a-zA-Z_][a-zA-Z0-9_.]*\b"),
     "остаток от переменной: проверить ноль"),
    # --- аллокации из внешних длин (DoS/ jetsam) ---
    ("warn", "data-count-var", re.compile(r"\bData\(count:\s*[a-zA-Z_]"),
     "Data(count:) из переменной длины: нужен кап"),
    ("warn", "array-repeat-var",
     re.compile(r"Array\(repeating:[^,]+,\s*count:\s*[a-zA-Z_]"),
     "Array(repeating:count:) из переменной: нужен кап"),
    ("warn", "reserve-var", re.compile(r"reserveCapacity\(\s*[a-zA-Z_]"),
     "reserveCapacity из переменной: нужен кап"),
    ("warn", "read-to-end", re.compile(r"readDataToEndOfFile|availableData"),
     "чтение до конца без капа: гость/файл может раздуть память"),
    ("warn", "contents-of", re.compile(r"Data\(contentsOf:|String\(contentsOf:"),
     "чтение файла целиком без проверки размера"),
    ("warn", "prefix-var", re.compile(r"\.prefix\(\s*[a-zA-Z_][^)]*\)"),
     "prefix(переменная): отрицательное значение — краш"),
    # --- пути и удаления ---
    ("warn", "remove-item", re.compile(r"removeItem\(at"),
     "removeItem: проверить, что путь внутри контейнера"),
    ("warn", "appending-var",
     re.compile(r"appendingPathComponent\(\s*[a-zA-Z_]"),
     "appendingPathComponent(переменная): ../ traversal?"),
    ("warn", "path-interp", re.compile(r'"/[^"]*\\\('),
     "путь интерполяцией: traversal/инъекция в путь"),
    ("warn", "symlink", re.compile(r"createSymbolicLink|destinationOfSymbolicLink"),
     "симлинки: цель может вести вне контейнера"),
    # --- инъекции ---
    ("warn", "serial-interp", re.compile(r"(?:send|write|typeText)\([^)]*\\\("),
     "интерполяция в serial/ввод гостя: вторая строка = команда"),
    ("warn", "shell-string", re.compile(r'"/bin/(?:sh|bash)|Process\(\)'),
     "shell/Process: инъекция через аргументы"),
    ("warn", "predicate-format", re.compile(r"NSPredicate\(format:.*\\\(|String\(format:.*%@"),
     "format-строка с подстановкой: инъекция/краш формата"),
    # --- сеть ---
    ("warn", "http-clear", re.compile(r'"http://'),
     "http:// без TLS: перехват/подмена образа"),
    ("warn", "url-force", re.compile(r"URL\(string:[^)]*\)!"),
     "URL(string:)! — краш на невалидной строке"),
    ("warn", "no-timeout", re.compile(r"URLSession\.shared\.dataTask"),
     "dataTask без явного таймаута: зависание загрузки"),
    # --- гонки и потоки ---
    ("warn", "unchecked-sendable", re.compile(r"@unchecked Sendable"),
     "@unchecked Sendable: гонки компилятор не ловит"),
    ("warn", "nonisolated-unsafe", re.compile(r"nonisolated\(unsafe\)"),
     "nonisolated(unsafe): ручная синхронизация?"),
    ("warn", "semaphore-wait", re.compile(r"\.wait\(\)|DispatchSemaphore"),
     "семафор wait: дедлок на главном потоке?"),
    ("warn", "thread-sleep", re.compile(r"Thread\.sleep|usleep\(|sleep\("),
     "sleep в коде: блокировка потока/UI"),
    ("warn", "global-queue", re.compile(r"DispatchQueue\.global"),
     "global queue + захват состояния: гонка?"),
    ("warn", "timer-no-invalidate", re.compile(r"Timer\.scheduledTimer"),
     "Timer: invalidate при уходе с экрана?"),
    # --- UI-фризы ---
    ("warn", "main-sync", re.compile(r"DispatchQueue\.main\.sync"),
     "main.sync: классический дедлок/фриз UI"),
    ("warn", "repeat-forever", re.compile(r"repeatForever"),
     "repeatForever анимация: останавливается ли при уходе/выключении"),
    ("warn", "wait-until-exit", re.compile(r"waitUntilExit"),
     "waitUntilExit: блокировка потока"),
    ("warn", "sync-io-view", re.compile(r"Data\(contentsOf:|String\(contentsOf:|contentsOfDirectory"),
     "синхронный IO: не на main actor / не в body?"),
    # --- рост без границ ---
    ("warn", "defaults-append",
     re.compile(r"UserDefaults.*(?:append|\+=)|\.append\(.*\)\s*\n?.*UserDefaults"),
     "рост массива в UserDefaults без капа"),
    ("warn", "history-append", re.compile(r"(?:history|journal|log)\w*\.append\("),
     "журнал/история append: есть ли кап хвоста"),
    # --- секреты ---
    ("error", "secret-token",
     re.compile(r"ghp_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}"),
     "похожий на настоящий токен/ключ в исходниках"),
    ("warn", "secret-word",
     re.compile(r'(?i)(?:password|passwd|api[_-]?key|secret)\s*[:=]\s*"[^"]{4,}"'),
     "пароль/ключ строкой в исходниках"),
    # --- прочее опасное ---
    ("warn", "open-url-var", re.compile(r"openURL\(|UIApplication\.shared\.open\("),
     "open URL из переменной: чужая схема/фишинг"),
    ("warn", "pasteboard", re.compile(r"UIPasteboard\.general\.string\s*="),
     "запись в общий буфер: утечка/подмена"),
    ("warn", "random-weak", re.compile(r"\brand\(\)|arc4random\(\)\s*%"),
     "слабый/ biased random"),
    ("warn", "date-force", re.compile(r"Calendar\.current\.date\(.*\)!"),
     "date(...)! — краш на краевых датах"),
]

def strip_comments_and_strings(line):
    line = re.sub(r'"(?:\\.|[^"\\])*"', '""', line)
    return line.split("//")[0]

def audit_one_file(args):
    root, f = args
    findings = []
    if True:
        text = f.read_text(encoding="utf-8", errors="replace")
        rel = f.relative_to(root.parent)
        # баланс скобок по файлу (грубо, без строк/комментариев)
        clean = "\n".join(strip_comments_and_strings(l)
                          for l in text.splitlines())
        for a, b in (("{", "}"), ("(", ")"), ("[", "]")):
            if clean.count(a) != clean.count(b):
                findings.append(("error", "braces", str(rel), 0,
                                 f"несбалансированные {a}{b}: "
                                 f"{clean.count(a)} vs {clean.count(b)}"))
        for i, line in enumerate(text.splitlines(), 1):
            code = strip_comments_and_strings(line)
            for level, name, rx, msg in CHECKS:
                if rx.search(code):
                    findings.append((level, name, str(rel), i,
                                     f"{msg}: {line.strip()[:90]}"))
            # минимализм ошибок: длинные строковые литералы в
            # пользовательских сообщениях — советы вместо ошибки
            for m in re.finditer(r'"((?:\\.|[^"\\])*)"', line):
                s = m.group(1)
                if len(s) > 140 and re.search(r"[а-яА-Я]", s):
                    findings.append(("warn", "long-string", str(rel), i,
                                     f"длинная строка {len(s)} симв.: "
                                     f"{s[:70]}…"))
    return findings

def audit_swift(root: Path):
    """Параллельный поиск: все файлы × все классы правил сразу.
    Десятки уязвимостей за один проход; порядок детерминирован
    сортировкой, дубли (тот же класс/файл/строка) схлопываются."""
    files = sorted(root.rglob("*.swift"))
    workers = min(32, (os.cpu_count() or 4) * 4, max(1, len(files)))
    findings = []
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for part in pool.map(audit_one_file,
                             [(root, f) for f in files]):
            findings.extend(part)
    seen, uniq = set(), []
    for item in sorted(findings, key=lambda x: (x[2], x[3], x[1])):
        key = item[:4]
        if key not in seen:
            seen.add(key)
            uniq.append(item)
    return uniq

def audit_invariants(root: Path):
    """Инварианты безопасности, которые симуляция предполагает.
    Если код их нарушает — модель врёт, это error."""
    out = []
    def read(p):
        f = root / p
        return f.read_text(encoding="utf-8", errors="replace") \
            if f.exists() else ""
    jit = read("LinovaVM/Services/JITManager.swift")
    eng = read("LinovaVM/Services/Engine.swift")
    if 'hasPrefix("10.7.")' not in jit and "10.7." not in jit:
        out.append(("error", "gate-10.7", "JITManager.swift", 0,
                    "гейт JIT не требует туннель 10.7.*"))
    if "other-utun" in jit and "isReadyNow" in jit:
        # other-utun допустим как диагностика, но не как готовность
        ready = jit.split("isReadyNow", 1)[-1][:600]
        if "other-utun" in ready and "10.7" not in ready:
            out.append(("error", "gate-other-utun", "JITManager.swift",
                        0, "isReadyNow пропускает other-utun"))
    if "qemu-tci" not in eng:
        out.append(("warn", "tci-engine", "Engine.swift", 0,
                    "в Engine нет TCI-близнеца: без JIT запуска нет"))
    cd = read("LinovaVM/Services/CrashDoctor.swift")
    vm = read("LinovaVM/Services/VMController.swift")
    st = read("LinovaVM/Services/Stability.swift")
    for marker, name, msg in [
        ("jitCircuitBreakerReason", "jit-breaker",
         "нет ИИ-предохранителя JIT: повторный brk-краш не уходит в TCI"),
        ("readyStable", "jit-stable",
         "нет окна стабильности JIT перед qemu_init"),
        ("fitMemory", "fit-memory",
         "нет jetsam-подгонки RAM/tb/звука до старта"),
    ]:
        if marker not in cd + vm + st + jit:
            out.append(("error", name, "Services", 0, msg))
    if "consecutiveJITCrashes" not in cd:
        out.append(("error", "monte-carlo-stateful",
                    "CrashDoctor.swift", 0,
                    "Monte Carlo не моделирует предохранитель"))
    if "dladdr" not in eng:
        out.append(("warn", "dlopen-identity", "Engine.swift", 0,
                    "нет проверки dladdr: dlopen может разрешить "
                    "qemu_init в JIT-образ"))
    return out

# ---------- безопасные автоисправления ----------

def autofix(root: Path):
    """Только идемпотентные правки без изменения семантики."""
    fixed = []
    for f in sorted(root.rglob("*.swift")) + \
            sorted(root.rglob("*.md")):
        text = f.read_text(encoding="utf-8", errors="replace")
        new = "\n".join(l.rstrip() for l in text.split("\n"))
        if new and not new.endswith("\n"):
            new += "\n"
        if new != text:
            f.write_text(new, encoding="utf-8")
            fixed.append(str(f.relative_to(root.parent)))
    return fixed

def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    root = Path(args[0]).expanduser() if args else \
        Path.home() / "workspace/alpine-vm-ios"
    sim = simulate_launch()
    acts = simulate_user_actions(root)
    findings = audit_invariants(root) + audit_swift(root)
    fixed = autofix(root) if "--fix" in sys.argv else []
    errors = [f for f in findings if f[0] == "error"]
    if "--json" in sys.argv:
        print(json.dumps({"simulation": sim, "user_actions": acts,
                          "findings": findings,
                          "fixed": fixed}, ensure_ascii=False, indent=1))
    else:
        print(f"🩺 LinovaVM Doctor: {root}")
        print(f"Симуляция: {sim['total']} комбинаций · гейт блокирует "
              f"{sim['blocked']} · безопасный TCI {sim['safe_tci']} · "
              f"живой JIT {sim['ok_jit']} · достижимых крашей "
              f"{len(sim['crash_reachable'])}")
        print(f"Действия пользователя: {acts['total']} "
              f"({acts['common']} обычных, "
              f"{acts['unreal']} нереалистичных) · "
              f"защищено {acts['guarded']} · "
              f"без гарда {len(acts['unguarded'])}")
        for u in acts["unguarded"]:
            print(f"  уязвимость: {u}")
        for risk in sim["risks"]:
            print(f"  риск: {risk}")
        for level, name, path, line, msg in findings:
            loc = f"{path}:{line}" if line else path
            print(f"  [{level}] {name} {loc} — {msg}")
        if fixed:
            print(f"Автоисправлено файлов: {len(fixed)}")
            for f in fixed:
                print(f"  fix: {f}")
        by_class = {}
        for level, name, *_ in findings:
            by_class.setdefault(name, [0, 0])
            by_class[name][0 if level == "error" else 1] += 1
        print(f"Классов уязвимостей проверено: {len(CHECKS)} · "
              f"с находками: {len(by_class)}")
        for name, (e, w) in sorted(by_class.items(),
                                   key=lambda kv: -(kv[1][0] * 100
                                                    + kv[1][1])):
            print(f"  класс {name}: error {e}, warn {w}")
        print(f"Итого: ошибок {len(errors)}, предупреждений "
              f"{len(findings) - len(errors)}")
    return 1 if errors or acts["unguarded"] else 0

if __name__ == "__main__":
    sys.exit(main())
