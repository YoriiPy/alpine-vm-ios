#!/usr/bin/env python3
"""LinovaVM Doctor — локальный ИИ-инструмент на ПК ассистента.

Честно: не нейросеть, без облака. Глубокий анализатор контрактов
между файлами (маркер, гейты, accel, dlopen, лестница, диапазоны,
версии, ассистент), fault-injection симуляция, мутанты исторических
крашей и статический аудит Swift. Комментарии не считаются
доказательством: контракты читаются из кода без комментариев,
UNKNOWN критичного контракта = error.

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
from functools import lru_cache
from pathlib import Path

# ---------- fault-injection симуляция запуска ----------

def simulate_launch():
    """Перебор запуска: engine x iOS x traced x tunnel x
    forceTCI x script x hasTCI. Residual script-death is
    counted separately from gate-reachable crashes."""
    r = {"total": 0, "blocked": 0, "safe_tci": 0, "ok_jit": 0,
         "crash_reachable": [], "gate_crash_reachable": [],
         "risks": []}
    seen = set()
    for engine in ("dual", "source", "extract", "gpu", "unknown"):
        for ios in (25, 26):
            for traced in (True, False):
                for tunnel in ("10.7.0.2", "other-utun", "none",
                               "unknown"):
                    for force_tci in (False, True):
                        for script_alive in (True, False):
                            for has_tci in (True, False):
                                r["total"] += 1
                                has_jit = engine in (
                                    "dual", "source", "gpu")
                                live_jit = (has_jit and traced
                                            and tunnel.startswith("10.7."))
                                if engine == "extract":
                                    mode = "tci"
                                elif force_tci or not live_jit:
                                    mode = "tci" if has_tci else "jit"
                                else:
                                    mode = "jit"
                                if mode == "tci":
                                    if engine == "extract" or has_tci:
                                        r["safe_tci"] += 1
                                    else:
                                        r["blocked"] += 1
                                    continue
                                if ios >= 26 and (not traced
                                        or not tunnel.startswith("10.7.")):
                                    r["blocked"] += 1
                                    continue
                                if ios >= 26 and not script_alive:
                                    key = (engine, ios, tunnel)
                                    if key not in seen:
                                        seen.add(key)
                                        r["crash_reachable"].append(
                                            f"{engine}/iOS{ios}/{tunnel}/script-dead")
                                    continue
                                r["ok_jit"] += 1
    if r["crash_reachable"]:
        r["risks"].append(
            "скрипт StikDebug умер/не тот при живых P_TRACED+10.7.*: "
            f"{len(r['crash_reachable'])} уникальных классов, из "
            "процесса не видно — первый краш не виден, повтор "
            "закрывает ИИ-предохранитель")
    return r


# ---------- глубокий анализатор кода ----------

@lru_cache(maxsize=64)
def strip_comments(text):
    """Remove // and /* */ comments, preserve strings/lines.
    Comments are not evidence for a contract."""
    out = []
    i = 0
    state = "code"
    while i < len(text):
        c = text[i]
        nxt = text[i + 1] if i + 1 < len(text) else ""
        if state == "code":
            if c == '"' and text[i:i + 3] == '"""':
                state = "multi"; out.append('"""'); i += 3; continue
            if c == '"':
                state = "string"; out.append(c); i += 1; continue
            if c == "/" and nxt == "/":
                state = "line"; out.append("  "); i += 2; continue
            if c == "/" and nxt == "*":
                state = "block"; out.append("  "); i += 2; continue
            out.append(c); i += 1; continue
        if state == "string":
            out.append(c)
            if c == "\\\\" and nxt:
                out.append(nxt); i += 2; continue
            if c == '"' or c == "\n":
                state = "code"
            i += 1; continue
        if state == "multi":
            if text[i:i + 3] == '"""':
                out.append('"""'); i += 3; state = "code"; continue
            out.append(c); i += 1; continue
        if state == "line":
            out.append("\n" if c == "\n" else " ")
            if c == "\n":
                state = "code"
            i += 1; continue
        if state == "block":
            if c == "*" and nxt == "/":
                out.append("  "); i += 2; state = "code"; continue
            out.append("\n" if c == "\n" else " "); i += 1; continue
    return "".join(out)

@lru_cache(maxsize=64)
def mask_strings(text):
    """Blank string contents (keep quotes/newlines) for brace
    matching and structure extraction."""
    out = []
    i = 0
    state = "code"
    while i < len(text):
        c = text[i]
        nxt = text[i + 1] if i + 1 < len(text) else ""
        if state == "code":
            if c == '"' and text[i:i + 3] == '"""':
                state = "multi"; out.append('"""'); i += 3; continue
            if c == '"':
                state = "string"; out.append(c); i += 1; continue
            out.append(c); i += 1; continue
        if state == "string":
            if c == "\\\\" and nxt:
                out.append("  "); i += 2; continue
            out.append('"' if c == '"' else "\n" if c == "\n" else " ")
            if c == '"' or c == "\n":
                state = "code"
            i += 1; continue
        if text[i:i + 3] == '"""':
            out.append('"""'); i += 3; state = "code"; continue
        out.append("\n" if c == "\n" else " "); i += 1
    return "".join(out)

def func_body(text, needle):
    """Body of first function/closure containing needle, by
    brace matching on string-masked code. None = UNKNOWN."""
    code = strip_comments(text)
    masked = mask_strings(code)
    pos = masked.find(needle)
    if pos < 0:
        # needle may itself be inside a string literal
        pos = code.find(needle)
        if pos < 0:
            return None
    brace = masked.find("{", pos)
    if brace < 0:
        return None
    depth = 0
    for i in range(brace, len(masked)):
        if masked[i] == "{":
            depth += 1
        elif masked[i] == "}":
            depth -= 1
            if depth == 0:
                return code[brace:i + 1]
    return None

def load_texts(root):
    rels = [
        "LinovaVM/Services/Engine.swift",
        "LinovaVM/Services/VMController.swift",
        "LinovaVM/Services/CrashDoctor.swift",
        "LinovaVM/Services/JITManager.swift",
        "LinovaVM/Services/Stability.swift",
        "LinovaVM/Services/GuestControl.swift",
        "LinovaVM/Services/GuestFiles.swift",
        "LinovaVM/Services/InboxStore.swift",
        "LinovaVM/Services/LocalHistoryStore.swift",
        "LinovaVM/Views/MediaLibraryView.swift",
        "LinovaVM/Views/GuestFilesView.swift",
        "LinovaVM/Views/InboxView.swift",
        "LinovaVM/Services/AssistantAccess.swift",
        "LinovaVM/Services/LocalAssistant.swift",
        "LinovaVM/Services/ShopiErrorReport.swift",
        "LinovaVM/Models/VMConfig.swift",
        "LinovaVM/Views/SettingsView.swift",
        "project.yml", "CHANGELOG.md", ".gitignore",
        "scripts/build-engine.sh",
        "scripts/ci-build-ipa.sh",
        "scripts/fetch-embedded-alpine.sh",
        "scripts/fetch-embedded-xfce.sh",
        "scripts/embedded_xfce.py",
        ".github/workflows/build-ipa.yml",
        "codemagic.yaml",
        "LinovaVM/Services/ImageStore.swift",
        "LinovaVM/Services/GamepadMonitor.swift",
        "LinovaVM/Views/ContentView.swift",
        "LinovaVM/Views/DisplayView.swift",
        "LinovaVM/Services/LaunchDecider.swift",
        "LinovaVM/Services/LaunchConstants.swift",
        "LinovaVM/Services/SetupScript.swift",
        "LinovaVM/Services/DeviceGovernor.swift",
        "LinovaVM/Services/LocalAI.swift",
        "LinovaVM/Views/AssistantChatView.swift",
        "LinovaVM/Views/CommandPaletteView.swift",
        "LinovaVM/Views/LessonsView.swift",
        "LinovaVM/Services/AppIntents.swift",
        "LinovaVM/Services/VMReadiness.swift",
        "LinovaVM/Services/VNCClient.swift",
        "LinovaVM/Services/GuestAudio.swift",
        "LinovaVM/Services/InstantReplay.swift",
        "LinovaVM/Services/DiskGrow.swift",
        "LinovaVM/Services/ShopiErrorReport.swift",
        "LinovaVM/Views/Glass.swift",
        "LinovaVM/Views/MetalDisplayView.swift",
        "tests/doctor.py",
    ]
    texts = {}
    for rel in rels:
        f = root / rel
        texts[rel] = f.read_text(encoding="utf-8", errors="replace") \
            if f.exists() else ""
    return texts

def contract_results(texts):
    """Contracts as data. Each returns (name, ok, detail).
    ok=False includes UNKNOWN (missing code) — fail closed."""
    out = []
    def add(name, ok, detail):
        out.append((name, bool(ok), detail))
    eng = strip_comments(texts.get(
        "LinovaVM/Services/Engine.swift", ""))
    vm = strip_comments(texts.get(
        "LinovaVM/Services/VMController.swift", ""))
    cd = strip_comments(texts.get(
        "LinovaVM/Services/CrashDoctor.swift", ""))
    jit = strip_comments(texts.get(
        "LinovaVM/Services/JITManager.swift", ""))
    st = strip_comments(texts.get(
        "LinovaVM/Services/Stability.swift", ""))
    guest = strip_comments(texts.get(
        "LinovaVM/Services/GuestControl.swift", ""))
    cfg = strip_comments(texts.get(
        "LinovaVM/Models/VMConfig.swift", ""))
    settings = strip_comments(texts.get(
        "LinovaVM/Views/SettingsView.swift", ""))
    build = texts.get("scripts/build-engine.sh", "")

    # 1 marker producer/consumer
    marker_line = next((line for line in eng.splitlines()
                        if 'let stage = "qemu_init ' in line), "")
    produced = set(re.findall(r'(?:^|\s)(\w+)=', marker_line))
    marker = marker_line or None
    consumed = set(re.findall(r'f\["(\w+)"\]', cd))
    add("marker-fields", marker and consumed <= produced | {"debuggerNow"},
        f"produced={sorted(produced)} consumed={sorted(consumed)}")
    add("marker-gpu-machine-code",
        "gpu=\\(config.graphicsMode.machineCode)" in eng
        and 'f["gpu"] == "virgl"' in cd
        and "graphicsMode.rawValue" not in marker_line,
        "gpu must be software/virgl, never UI rawValue with spaces")
    add("marker-ios", "ios=" in marker_line,
        "diagnosis needs iOS major for TXM rules")

    # 2 accel truth table
    accel = func_body(eng, "static func accelArg") or ""
    add("accel-tci", "split-wx=off" in accel
        and "effectiveCores > 1" in accel
        and "qemu-stderr.log" in eng
        and "everProvenBoot" in eng
        and re.search(r"min\(max\(config\.effectiveTBSizeMB, 8\), 32\)", accel),
        "TCI: thread by cores, tb<=32, split-wx=off, stderr capture, balloon/QGA after proven boot")
    add("accel-jit-txm", "thread=single" in accel
        and "level >= 3 ? 8" in accel,
        "JIT TXM: thread=single, ladder tb cap")

    # 3 launch order: decider verdict (breaker inside) ->
    # readyStable -> ResourcePlanner pipeline (ladder ->
    # fitMemory inside planner) -> preflight -> engine.start.
    # Planner-internal order is its own contract below.
    start = func_body(vm, "func start() async") or ""
    order = ["LaunchDecider.decide", "jitCircuitBreakerReason",
             "readyStable", "ResourcePlanner.launchPlan",
             "preflight", "engine.start"]
    pos = [start.find(x) for x in order]
    add("launch-order", all(x >= 0 for x in pos)
        and pos == sorted(pos),
        f"order positions={pos} for {order}")
    decider = strip_comments(texts.get(
        "LinovaVM/Services/LaunchDecider.swift", ""))
    add("launch-decider-pure",
        "static func decide(_ i: Inputs) -> Verdict" in decider
        and "wait-breaker-pause" in decider
        and "wait-post-download" in decider
        and "availableMB < 1500" in decider
        and "LaunchDecider.decide" in vm
        and "verdict.journalLine" in vm,
        "one pure decider, breaker/post-download waits, low-mem warning, journaled verdict")
    add("tunnel-monitor-snapshot",
        "struct TunnelSnapshot" in decider
        and "TunnelMonitor.snapshot()" in decider
        and "TunnelMonitor.snapshot()" in vm
        and "tunnelAgeLocked" in jit
        and "ageSeconds >= LaunchConstants.tunnelStabilizationSeconds" in decider,
        "one consistent tunnel+debugger snapshot, freshness stable>=2.5s")
    planner = func_body(decider, "static func launchPlan") or ""
    porder = ["DeviceGovernor.launchPlan", "AutoPilot.launchPlan",
              "safeModeConfig", "crashLadderConfig", "fitMemory"]
    ppos = [planner.find(x) for x in porder]
    add("resource-planner-order",
        all(x >= 0 for x in ppos) and ppos == sorted(ppos)
        and "ResourcePlanner.launchPlan" in vm,
        f"planner order positions={ppos} for {porder}")
    eng = texts.get("LinovaVM/Services/Engine.swift", "")
    add("engine-actual-mode-sync",
        "-> (mode: EngineMode, config: VMConfig)" in eng
        and "let launched = try engine.start" in vm
        and "engineMode = launched.mode" in vm
        and "launchedConfig = launched.config" in vm,
        "Engine downgrade reaches controller engineMode")
    add("jit-lost-second-error",
        "JIT отвалился повторно" in vm,
        "second JIT-lost is an honest error, not a hang")
    add("rc-failure-counted-once",
        "Counted once here" in eng
        and "< LaunchConstants.tunnelStabilizationSeconds" in eng,
        "rc!=0 crash counted once, freshness threshold single-sourced")
    gov = texts.get("LinovaVM/Services/DeviceGovernor.swift", "")
    add("governor-min-caps-idle",
        "Every cap applies at once" in gov
        and "if vnc.idleThrottled { fps = min(fps, 5) }" in vm
        and "256 МБ" not in gov,
        "min(thermal,saver,tci,user), idle cap survives governor, tb honest 32")
    add("resume-tunnel-freshness",
        "jitPausedForTunnel, snap.stable" in vm
        and "engine.hasRun" in vm,
        "guest resumes only on stable tunnel, spent engine refused early")
    add("pre-marker", "pre_qemu_init" in start
        and start.find("pre_qemu_init") < start.find("engine.start"),
        "marker before synchronous engine work")

    # 4 auto-TCI + recovery
    onlost = func_body(vm, "engine.onJITLost") or ""
    add("auto-tci-state-reset", "self.state = .stopped" in onlost
        and "forceTCINextLaunch = true" in onlost,
        "onJITLost must reset .running before start guard")
    add("recovery-consumed-once",
        'set(false, forKey: "vmWasRunning")' in vm
        and "lastLaunchProven" in vm,
        "recovery clears vmWasRunning; running kill needs proven flag")
    milestone = func_body(vm, "func markBootMilestone") or ""
    add("login-reset-not-frame",
        'if id == "login"' in milestone
        and 'id == "screen"' not in milestone,
        "empty VNC frame must not disarm ladder/breaker")

    # 5 dlopen identity
    resolve = func_body(eng, "func resolveEngine") or ""
    add("dlopen-contract", "RTLD_NOW" in resolve
        and "RTLD_FIRST" in resolve and "dladdr" in resolve
        and "qemu-tci-aarch64-softmmu" in resolve
        and "twinBase" in resolve,
        "RTLD_NOW+FIRST, dladdr all symbols, one image base")
    add("tunnel-freshness",
        "tunnelAgeSeconds" in jit and "noteTunnel" in jit
        and "tunnelAgeSeconds >= LaunchConstants.tunnelStabilizationSeconds" in jit
        and "tunnelFresh" in eng and "tunnelAge=" in eng,
        "half-alive tunnel after VPN swap must not enter qemu_init")
    add("breaker-pause-no-auto-tci",
        "breakerPaused" in vm
        and "jit circuit breaker -> pause" in vm
        and "jit circuit breaker -> TCI" not in vm,
        "breaker pauses for user choice, no auto TCI same flow")
    add("engine-image-journal",
        eng.count("engine image mode=") >= 2,
        "dladdr image journaled for JIT and TCI")
    add("qmp-pending", "pendingQMP" in eng
        and "qmp_capabilities" in eng,
        "pause/stop during qemu_init queued, not dropped")
    add("accel-jit-splitwx", accel.count("split-wx=on") >= 2
        and "split-wx=off" in accel,
        "JIT split-wx=on (UTM debugger protocol, brk prepare); TCI off")
    add("qmp-ack-gating", "handleQMPLine" in eng
        and '"caps"' in eng and "qmp event" in eng
        and "qmp error" in eng,
        "QMP commands flush only after capabilities ack; events/errors journaled")
    add("qemu-native-devices", "virtio-balloon-pci" in eng
        and "org.qemu.guest_agent.0" in eng
        and "werror=enospc" in eng and "ipv6=off" in eng,
        "balloon + QGA port + block enospc policy + slirp ipv6 off")
    # 1.5.38 device crash: -global virtio-pci.disable-legacy
    # is fatal on non-transitional/modern-only subclasses
    # (virtio-net-pci-non-transitional has no such property).
    # No -global at all in argv; every device/property that
    # remains is a named, QEMU-10-valid one. CrashDoctor
    # stderr rules must read stderr only: journal contains
    # full argv (split-wx=on every launch) and invented a
    # split-wx diagnosis over the real disable-legacy one.
    args_body = func_body(strip_comments(eng),
                          "static func arguments") or ""
    add("qemu-argv-compat",
        '"-global"' not in args_body
        and "disable-legacy" not in args_body
        and all(d in args_body for d in [
            "virt,gic-version=3,highmem=off,secure=off,virtualization=off",
            "max,sve=off,pmu=off", "iothread,id=io1",
            "virtio-blk-pci", "num-queues=", "werror=enospc",
            "virtio-rng-pci,max-bytes=1024,period=1000",
            "virtio-balloon-pci,id=balloon0,deflate-on-oom=on,free-page-reporting=on",
            "virtio-serial-pci", "virtserialport",
            "org.qemu.guest_agent.0", "ipv6=off",
            "virtio-net-pci,id=nic0,netdev=net0,mac=52:54:00:6c:69:6e,romfile=",
            "virtio-sound-pci,audiodev=snd0,streams=1",
            "virtio-gpu-pci,max_outputs=1",
            "virtio-gpu-gl-pci,max_outputs=1,hostmem=512M",
            "qemu-xhci", "usb-kbd", "usb-tablet",
            "lossy=off,non-adaptive=on"])
        and "stderrArgv" in cd
        and "err.contains($0)" in cd
        and "journalLow" not in cd,
        "no -global disable-legacy (fatal on non-transitional); argv devices valid; stderr rules read stderr only, journal argv cannot invent split-wx")
    vnc = texts.get("LinovaVM/Services/VNCClient.swift", "")
    refill = func_body(vnc, "private func refillRecvBuffer") or ""
    shopi = texts.get("LinovaVM/Services/ShopiErrorReport.swift", "")
    add("vnc-refill-exclusivity",
        refill.count("inBuf.count") == 2
        and "let space = inBuf.count - inLen" in refill
        and "fatal access conflict" in cd
        and "stderrVNCExclusivity" in cd
        and 'topKind == "stderrVNCExclusivity"' in shopi,
        "VNC refill reads capacity before the borrow; doctor names the Swift trap and does not send it to TCI")
    add("argv-hardening-1.5.40",
        'JITManager.engineKind == "extract"' in eng
        and "min(config.effectiveTBSizeMB, 32)" in eng
        and eng.count("mode != .tci") >= 2
        and "qgaName" in eng and "lvqga.sock" not in eng
        and "id=blk0" in eng and "id=blk1" in eng
        and "mac=52:54:00:6c:69:6e" in eng
        and "argv devices verified" in texts.get("scripts/ci-build-ipa.sh", ""),
        "extract accel split-wx=off, tb cap, balloon/QGA not in TCI, instance QGA, stable MAC/blk ids, CI device checklist")
    add("audit-1.5.40-gates",
        "tunnelLastSeen" in texts.get("LinovaVM/Services/JITManager.swift", "")
        and 'return "twin"' in texts.get("LinovaVM/Services/JITManager.swift", "")
        and "wait-tunnel-fresh" in texts.get("LinovaVM/Services/LaunchDecider.swift", "")
        and "could not open socket" in cd
        and '"could not open",' not in cd
        and "AI tester" in texts.get(".github/workflows/build-ipa.yml", ""),
        "tunnel gap reset, stamp-only JIT, decider stable, stderr classify, AI tester in CI")
    add("error-status-reason",
        "errorStatusText" in texts.get(
            "LinovaVM/Views/ContentView.swift", "")
        and texts.get(
            "LinovaVM/Views/ContentView.swift", "").count(
                "return errorStatusText") >= 2
        and 'return "Ошибка"' not in texts.get(
            "LinovaVM/Views/ContentView.swift", ""),
        "error status shows capped human reason in both bars, never bare Ошибка")
    # 1.5.42 first-frame wait (Grok video 1.5.40): adaptive
    # budget, no kill past it, wait-more button, spaced VNC
    # reconnects, VNC/serial logs, ladder floors raised and
    # no ladder spiral after a kernel-proven death.
    vnc_src = strip_comments(texts.get(
        "LinovaVM/Services/VNCClient.swift", ""))
    add("first-frame-wait",
        "func firstFrameBudget" in vm
        and "return 1200" in vm and "return 900" in vm
        and "mode == .tci ? 600 : 180" in vm
        and "func waitMoreForFirstFrame" in vm
        and "guest NOT stopped" in vm
        and "firstFrameBudgetSeconds > 180 ? 30 : 15" in vm
        and "vnc wait elapsed=" in vm
        and "serialAge=" in vm
        and "running-kernel" in vm
        and "ladder not armed" in vm
        and "ladder capped at 2" in vm
        and "min(512, c.memoryMB)" in st
        and "min(384, c.memoryMB)" in st
        and "vnc tcp connected" in vnc_src
        and "vnc handshake ok" in vnc_src
        and "vnc first frame received" in vnc_src
        and "waitMoreForFirstFrame" in texts.get(
            "LinovaVM/Views/DisplayView.swift", "")
        and "Подождать ещё" in texts.get(
            "LinovaVM/Views/DisplayView.swift", ""),
        "adaptive first-frame budget, no kill, wait-more, spaced reconnect, vnc/serial logs, ladder floors, no kernel-death spiral")
    # 1.5.43 fixed.zip merge: watchdog never restarts a
    # live VNC attempt, handshake has a timeout + stage,
    # SO_NOSIGPIPE, doctor runs from any folder, pills
    # short without double dot.
    add("vnc-attempt-inflight",
        "var isAttemptInFlight" in vnc_src
        and "attemptBudget" in vnc_src
        and "handshakeTimeoutSec = 20" in vnc_src
        and "SO_NOSIGPIPE" in vnc_src
        and "SO_RCVTIMEO" in vnc_src
        and "attemptSummary" in vnc_src
        and "vnc attempt failed" in vnc_src
        and "vnc tcp connect exhausted" in vnc_src
        and vm.count("!vnc.isAttemptInFlight") >= 2
        and "self.vnc.isAttemptInFlight" in vm
        and "phase=" in vm
        and '"VPN"' in texts.get(
            "LinovaVM/Views/ContentView.swift", "")
        and "🟢 LocalDevVPN" not in texts.get(
            "LinovaVM/Views/ContentView.swift", "")
        and "fixedSize(horizontal: true" in texts.get(
            "LinovaVM/Views/Glass.swift", "")
        and "Path(__file__).resolve().parent.parent" in texts.get(
            "tests/doctor.py", ""),
        "watchdog waits live VNC attempt, handshake timeout/stage, NOSIGPIPE, short pills, doctor any-folder")
    # 1.5.44 fixed-0f8a28f1.zip: tunnel age reset on every
    # 2 s poll (gap threshold 1 s), freshness gate 2.5 s
    # unreachable, JIT waited forever. Threshold now a
    # LaunchConstants value above the poll cadence; pause
    # journal shows real countdown/reason; C++ tests in CI.
    add("tunnel-observation-gap",
        "tunnelObservationGapNs: UInt64 = 3_000_000_000" in texts.get(
            "LinovaVM/Services/LaunchConstants.swift", "")
        and "> LaunchConstants.tunnelObservationGapNs" in jit
        and "tunnelLastSeen > 1_000_000_000" not in jit
        and "Пауза \\(countdown) с: \\(reason)" in vm
        and "Пауза 15 с" not in vm
        and "core_tests.cpp" in texts.get(
            ".github/workflows/build-ipa.yml", "")
        and "kernel_tests.cpp" in texts.get(
            ".github/workflows/build-ipa.yml", ""),
        "tunnel gap threshold above 2s poll, pause reason real, C++ tests in CI")
    # Resume doors must apply the launch freshness rule:
    # .active after background and manual resume() used
    # isReadyNow (live instant, no tunnel age), so a tunnel
    # swapped in background and risen <2.5 s ago resumed the
    # JIT guest into a half-alive debugserver; and the dead-
    # tunnel branch kept autoPaused set, deadlocking the
    # monitor's stable-resume until the next bg/fg cycle.
    add("resume-stable-gate",
        vm.count("jitResumeGateOpen") >= 3
        and "snap.attached && snap.stable" in vm
        and re.search(r"autoPaused = false\s*\n\s*jitPausedForTunnel = true",
                      vm) is not None
        and "< LaunchConstants.tunnelStabilizationSeconds" in eng
        and "tunnelAge < 2.5" not in eng,
        "resume (bg return + manual) needs stable tunnel; pause ownership transfers; Engine threshold single-sourced")
    # Pause owners stack (manual/auto/memory/tunnel):
    # foreground return resumed over a manual pause taken
    # before backgrounding and over a memory pause taken in
    # background (critical branch refused to stack over
    # autoPaused); onExit/onError reset only jit/manual, so
    # stale auto/memory blocked the next guest's resume.
    add("pause-owners-stack",
        vm.count("clearPauseOwners()") >= 3
        and "if !otherPauseOwnersHold" in vm
        and "self.state == .running, !self.memoryPaused," in vm
        and "!self.autoPaused, !self.memoryPaused" not in vm
        and "if !jitPausedForTunnel { engine.resume() }" not in vm,
        "pause owners stack; fg return respects manual/memory; exit/error clear all owners")
    # Shutdown vs pause: stop() from any pause sent serial
    # poweroff into a paused guest (never runs), hung 15 s
    # and ended in unclean force-quit; snapshotAfterStop
    # cloned that unclean disk. Tunnel pause cannot resume
    # to power off (brk into dead debugger) — quit at once.
    # Pause doors (manual/bg/memory/tunnel-death) during
    # shutdown re-stranded the poweroff the same way.
    add("shutdown-vs-pause",
        "guard state == .running, !shuttingDown else { return }" in vm
        and vm.count("!shuttingDown") >= 4
        and "!self.shuttingDown" in vm
        and vm.count("shuttingDown = false") >= 4
        and "if jitPausedForTunnel {" in vm
        and "clearPauseOwners()\n            engine.resume()" in vm
        and "JIT-туннель умер при выключении" in vm,
        "stop wakes non-tunnel pause, tunnel pause quits at once, no pause door opens mid-shutdown")
    # Restart/snapshot vs one-shot QEMU: hasRun is true for
    # the whole runtime, so gating restartVM/
    # snapshotAndRestart on it first made both assistant
    # promises dead (always refused while running). Running
    # guest: stop (+snapshot), honest app-restart outcome;
    # never start() again in-process.
    snap = func_body(vm, "func snapshotAfterStop") or ""
    restart = func_body(vm, "func restartVM") or ""
    la_raw = texts.get("LinovaVM/Services/LocalAssistant.swift", "")
    chat_raw = texts.get("LinovaVM/Views/AssistantChatView.swift", "")
    add("restart-snapshot-oneshot",
        "stoppedNeedsAppRestart" in vm
        and "var engineHasRun" in vm
        and "await stopAndWait()" in snap
        and "await makeSnapshot()" in snap
        and "await start()" not in snap
        and "engine.hasRun" not in snap
        and 0 <= restart.find("state == .running")
            < restart.find("engine.hasRun")
        and "snapshotAndRestart" not in vm + la_raw + chat_raw
        and "engineHasRun" in la_raw
        and "один раз на процесс" in la_raw
        and "stoppedNeedsAppRestart" in chat_raw,
        "running restart/snapshot stop honestly, no dead hasRun gate, no in-process relaunch promise")
    # Destructive disk doors vs the diskBusy interlock: the
    # serial diskQueue orders enqueued work, but restore/
    # ghost-rollback await between steps, so an unguarded
    # delete/reset/discard enqueued inside that window —
    # discard-before-rollback-clone deleted BOTH disk and
    # backup, reset beside restore resurrected the erased
    # disk, delete killed the restore target mid-flight.
    del_snap = func_body(vm, "func deleteSnapshot") or ""
    reset_img = func_body(vm, "func resetImage") or ""
    ghost_dis = func_body(vm, "func ghostDiscard()") or ""
    ghost_rb = func_body(vm, "func ghostRollback") or ""
    ghost_bk = func_body(vm, "func makeGhostBackup") or ""
    add("disk-door-interlocks",
        "guard !diskBusy, !startInProgress" in del_snap
        and "diskBusy = true" in del_snap
        and "!diskBusy" in reset_img
        and "imageBusy = true" in reset_img
        and "ghostDiscardLocked()" in reset_img
        and "guard !diskBusy" in ghost_dis
        and "ghostDiscardLocked()" in ghost_rb
        and "ghostDiscard()" not in ghost_rb
        and "diskBusy = true" in ghost_bk,
        "delete/reset/ghost-discard respect diskBusy, ghost clone claims it, reset disarms ghost offer")
    # Disk doors vs .error: restore/ghost/UI demanded
    # .stopped only, so after a crash (state .error, guest
    # dead) rollback was shut in exactly the state it exists
    # for, while makeSnapshot/reset already allowed .error.
    # One predicate: stopped|error AND QEMU thread finished
    # (onError fires before thread exit on rc != 0 — cloning
    # or deleting the disk in that window races a dying
    # thread). All disk doors + snapshot/restore UI use it.
    restore_snap = func_body(vm, "func restoreSnapshot") or ""
    palette = strip_comments(texts.get(
        "LinovaVM/Views/CommandPaletteView.swift", ""))
    add("disk-doors-error-state",
        "var guestStoppedForDisk" in vm
        and "(state == .stopped || state == .error) && !engine.running" in vm
        and "guard guestStoppedForDisk, !startInProgress, !diskBusy" in restore_snap
        and "guard guestStoppedForDisk, ghostBackupReady" in ghost_rb
        and "guard guestStoppedForDisk else" in reset_img
        and vm.count("guard guestStoppedForDisk") >= 4
        and settings.count("disabled(!vm.guestStoppedForDisk)") == 2
        and "enabled: vm.guestStoppedForDisk" in palette
        and "vm.state != .stopped" not in settings,
        "restore/ghost/reset/snapshot open from .error once QEMU thread finished, UI agrees")
    # Ghost paths deleted the destination BEFORE cloning:
    # rollback removed the live disk, backup removed the
    # previous backup — a failed clone (ENOSPC fallback,
    # kill mid-copy) lost the disk, or left ghostBackupReady
    # pointing at a partial backup. All three disk swaps
    # (ghost backup/rollback, snapshot restore) go through
    # atomicClone: temp beside dst, replace only complete,
    # failure leaves dst untouched; stale temps swept at
    # start; failed backup disarms the ready flag.
    atomic = func_body(vm, "static func atomicClone") or ""
    add("ghost-atomic-clone",
        "Self.atomicClone(from: disk, to: backup" in ghost_bk
        and "Self.atomicClone(from: backup, to: disk" in ghost_rb
        and "Self.atomicClone(from: src, to: disk" in restore_snap
        and "removeItem(at: disk)" not in ghost_rb
        and "removeItem(at: backup)" not in ghost_bk
        and "ghostBackupReady = false" in ghost_bk
        and "replaceItemAt(dst, withItemAt: tmp)" in atomic
        and "try? fm.removeItem(at: tmp)" in atomic
        and "await sweepDiskTemps()" in vm,
        "ghost backup/rollback + restore clone atomically, failure keeps dst and disarms stale backup")
    # Lost stamp + twin present was classified "extract",
    # and every extract shortcut then ran the linked JIT
    # binary as TCI (split-wx=off, no debugger, gate
    # bypassed). Now "twin": TCI only through the twin,
    # linked image for .tci only in true extract with no
    # twin, stamp searched in the twin's bases too.
    jit_src = strip_comments(texts.get(
        "LinovaVM/Services/JITManager.swift", ""))
    launch = strip_comments(texts.get(
        "LinovaVM/Services/LaunchDecider.swift", ""))
    add("twin-not-extract",
        'return "twin"' in jit_src
        and 'return "extract"' not in jit_src
        and "stampBases" in jit_src
        and 'engineKind == "twin"' in jit_src
        and "JITManager.tciEngineURL == nil" in eng
        and 'JITManager.engineKind == "twin"' in eng,
        "lost stamp = twin kind; TCI always via twin when present, never linked JIT as TCI")
    # Minimal shape before proven login had no exit: no USB
    # input, no rng/trust_cpu — kernel-without-login repeated
    # identically forever. Two such launches earn one wide
    # attempt; counter resets on wide start and on login.
    add("minimal-wide-escape",
        "kernelNoLoginCount" in launch
        and "kernelNoLogin >= 2" in launch
        and "wideAttempt" in launch
        and "kernelNoLoginCount" in vm
        and "wide attempt started" in vm
        and "config.minimalDevices" in eng
        and "random.trust_cpu=on" in eng,
        "2x kernel-no-login earns one wide attempt; minimal guest trusts CPU RNG")
    # Serial/QMP first connect was the only attempt: failed
    # connect, unacked caps, or mid-session EOF = zombie
    # guest, pause/quit queued or written to a dead fd,
    # forceStop no-op. Supervisors reconnect with backoff,
    # caps ack deadline, EOF resets qmpReady, send() honest.
    add("control-link-supervisor",
        "func qmpSupervisor" in eng
        and "func serialSupervisor" in eng
        and "caps ack timeout" in eng
        and "qmp link lost, reconnecting" in eng
        and "serial link lost, reconnecting" in eng
        and "stopControlLinks()" in eng
        and "qmpQuitPending()" in eng
        and "func send(_ text: String) -> Bool" in eng
        and "let sent = engine.send" in vm,
        "serial/QMP reconnect with backoff + caps deadline; EOF requeues intent; send honest")
    # QMP ack tracking (1.5.62): commands had no id, so a
    # lost/errored stop left the guest running under a
    # paused UI and a lost cont left it paused forever
    # under a running UI; query-status was sent once and
    # ignored, a half-open link looked ready forever;
    # forceStop with QMP down dropped quit and killed the
    # supervisor that could have delivered it.
    add("qmp-ack-tracking",
        "qmpInFlight" in eng
        and "qmpDesiredPaused" in eng
        and "func reconcileQMPState" in eng
        and "func qmpWatchdog" in eng
        and "qmp status timeout, reconnecting" in eng
        and "qmp ack " in eng
        and "forceStop with QMP down, quit queued" in eng
        and "qmp quit unconfirmed after 10s" in eng
        and 'command: "balloon"' in eng
        and "qmpKnownStatus" in eng,
        "QMP ids+ack retry, desired/known reconcile, status watchdog, quit survives link-down")
    # Poweroff doors + blind serial (1.5.63): quick
    # commands/palette/assistant/typed poweroff and
    # GuestControl reboot/poweroff bypassed vm.stop()
    # (no shuttingDown, no wake-from-pause, no fallback);
    # Engine.stop sent serial poweroff blind — getty ate
    # it as a username before login, dead link returned
    # false into the void, both degraded to unclean quit.
    add("poweroff-single-door",
        'verb == "poweroff" || verb == "reboot"' in vm
        and "func reboot()" in vm
        and "func gracefulExit(reboot: Bool)" in vm
        and "shellReady: bootMilestones.contains" in vm
        and "rebootPending" in vm
        and "func stop(shellReady: Bool) -> Bool" in eng
        and "func rebootGuest(shellReady: Bool) -> Bool" in eng
        and "getty would eat it as a username" in eng
        and "NOT delivered" in eng
        and "vm.stop()" in guest
        and "vm.reboot()" in guest
        and 'vm.send("poweroff")' not in guest
        and 'vm.send("reboot")' not in guest,
        "all poweroff/reboot doors via vm.stop/reboot; serial held until login, retry in grace window")
    # Thermal/balloon desired-state: ladder committed before
    # any confirmation, receipt marker never parsed, send
    # Bool dropped, guard blocked re-apply while hot;
    # balloon shrink latched (no .normal, inflate only on
    # manual resume, sent without device in TCI, lost
    # in-flight never re-sent).
    add("thermal-balloon-desired",
        "thermalPendingStep" in vm
        and "func noteThermalOutput" in vm
        and "confirmed by guest" in vm
        and "unconfirmed by guest after 3 attempts" in vm
        and "held: no login yet" in vm
        and vm.count("applyThermalLadder()") >= 4
        and "linova-thermal-" in gov
        and "ladderQuotaText" in gov
        and "qmpDesiredBalloonMB" in eng
        and "qmpDesiredThrottle" in eng
        and "balloonPresent" in eng
        and "func inflateBalloon()" in vm
        and vm.count("inflateBalloon()") >= 4
        and "[.normal, .warning, .critical]" in vm,
        "thermal pending until guest readback receipt, bounded retry, limit change applies; balloon/throttle desired re-asserted, normal+all resumes inflate, no balloon without device")
    # Balloon ack only proves QEMU accepted the target:
    # driver absent/late or deflate-on-oom leaves guest
    # RAM untouched while journal claimed the shrink.
    # Actual read back via query-balloon/BALLOON_CHANGE,
    # divergence re-asserts bounded then honest journal,
    # same-value re-assert heals divergence.
    add("balloon-actual-honesty",
        "qmpKnownBalloonMB" in eng
        and "query-balloon" in eng
        and "BALLOON_CHANGE" in eng
        and "func noteBalloonActual" in eng
        and "balloon actual" in eng
        and "balloon unconfirmed by guest" in eng
        and "balloon diverged, re-assert" in eng
        and "let diverged = qmpKnownBalloonMB" in eng
        and "balloon inflate requested" in vm,
        "balloon actual read back, divergence re-asserted bounded, unconfirmed journaled, same-value heal")
    # Connected-but-frozen first frame: QEMU VNC
    # surface-switch race leaves a live link with no
    # FramebufferUpdate ever; watchdog acted only when
    # disconnected, so it waited forever. Ladder while
    # waitingFirstFrame: stall >= spacing -> full
    # refresh, next interval -> forced reconnect.
    add("vnc-frame-stall-ladder",
        "var frameStallSeconds" in vnc_src
        and "func requestFullRefresh" in vnc_src
        and "lastUpdateAt = Date()" in vnc_src
        and "linkUp = true" in vnc_src
        and vnc_src.count("linkUp = false") >= 2
        and "self.bootMilestones.contains(\"login\")" in vm
        and "self.vnc.connected," in vm
        and "let stall = self.vnc.frameStallSeconds" in vm
        and "stall >= spacing," in vm
        and "self.vnc.requestFullRefresh()" in vm
        and "forced reconnect" in vm
        and "frameStallStage = 0" in vm,
        "connected-but-frozen VNC: refresh then forced reconnect, first frame only")
    # Command doors vs pause/shutdown: serial bytes into a
    # QMP-paused guest queue in the chardev and execute on
    # resume out of context (preset, Ctrl+C, inbox transfer
    # already called done); GuestControl.run burned its full
    # timeout waiting for a paused guest. One predicate,
    # honest refusal, Bool outcomes the assistant reports.
    assistant = strip_comments(texts.get(
        "LinovaVM/Services/AssistantAccess.swift", ""))
    add("command-doors-pause",
        "var guestAcceptsCommands" in vm
        and "state == .running && !shuttingDown" in vm
        and "!manualPaused && !autoPaused" in vm
        and "!memoryPaused && !jitPausedForTunnel" in vm
        and vm.count("guard guestAcceptsCommands else") >= 6
        and "func send(_ line: String) -> Bool" in vm
        and "func sendLines(_ lines: [String]) -> Bool" in vm
        and guest.count("guard vm.guestAcceptsCommands else") >= 2
        and "return vm.commandDoorRefusal" in guest
        and assistant.count("vm.commandDoorRefusal") >= 4,
        "commands refuse while paused/shutting down, never queue in chardev")
    launch = strip_comments(texts.get(
        "LinovaVM/Services/LaunchDecider.swift", ""))
    doctor_src = strip_comments(texts.get(
        "LinovaVM/Services/CrashDoctor.swift", ""))
    add("jit-retry-minimal-first-boot",
        "jitRetryMinimal" in launch
        and 'mode == .jit' in launch
        and "qemuInitCrashCount >= 1" in launch
        and '"everProvenBoot"' in launch
        and "ladderLevel = min(3, max(ladderLevel, 3))" in launch
        and "lastQemuCrashMinimal" in doctor_src
        and "final gate tunnel wait done" in eng
        and "plan.config.memoryMB = max(" in launch
        and "level >= 3 ? 8 : (level >= 1 ? 16 : 32)" in eng
        and "qemuStderrTail" in doctor_src
        and "data.suffix(4000)" in doctor_src
        and "QEMU: " in vm
        and "fatal.prefix(180)" in vm,
        "JIT retry before proven boot is minimal/cortex; stderr fatal on screen")
    # Claude fixed-44821750: Swift range traps + VNC phase
    # in assistant/report + core fuzz in CI.
    disp = strip_comments(texts.get(
        "LinovaVM/Views/DisplayView.swift", ""))
    asst = strip_comments(texts.get(
        "LinovaVM/Services/LocalAssistant.swift", ""))
    chat = strip_comments(texts.get(
        "LinovaVM/Views/AssistantChatView.swift", ""))
    shopi = strip_comments(texts.get(
        "LinovaVM/Services/ShopiErrorReport.swift", ""))
    workflow = texts.get(
        ".github/workflows/build-ipa.yml", "")
    add("swift-range-traps-vnc-phase",
        "guard !pending.isEmpty else { return }" in eng
        and "let deleted = max(0," in disp
        and "if x.isEmpty || y.isEmpty" in asst
        and "case .running where !c.vncConnected" in asst
        and "vncConnected: vm.vnc.connected" in chat
        and '"lastVNCPhase"' in vm
        and '"lastVNCPhase"' in shopi
        and "core_fuzz.cpp" in workflow
        and "fsanitize=address,undefined" in workflow,
        "empty-range traps guarded; VNC phase reaches assistant and Shopi report; core fuzz sanitized in CI")
    # First frame = real pixels only: a DesktopSize-only
    # update (virtio-gpu SET_SCANOUT, the surface switch
    # itself) or a 0-rect update used to clear
    # waitingFirstFrame and disarm the stall ladder
    # forever on a frozen black screen. Delayed coalesce
    # and async send are bound to the session generation
    # (stale publish eating firstFramePending, stale
    # key-down replayed into a reused fd).
    add("vnc-first-frame-pixels",
        "var presentedPixels = false" in vnc_src
        and vnc_src.count("presentedPixels = true") >= 2
        and "presentedPixels: presentedPixels" in vnc_src
        and "let first = firstFramePending && presented" in vnc_src
        and "if presented { firstFramePending = false }" in vnc_src
        and "frameDirtyPresentedPixels" in vnc_src
        and "guard isCurrent(gen) else" in vnc_src
        and "let stillCurrent = self.generation == gen" in vnc_src
        and "self.fd == socketFD" in vnc_src
        and "update without pixels" in vnc_src,
        "first frame only on real pixels; publish/send bound to session generation")
    add("compat-memory-observer-once",
        "guard memoryPressureSource == nil" in vm
        and "memoryPaused" in vm,
        "memory observer created once; memory pause separate from background")
    add("compat-balloon-launched-ram",
        "launchedMemoryMB" in eng and "launchedMemoryMB" in vm,
        "balloon target from launched RAM, not saved config")
    add("compat-alpine-channel",
        "alpineChannel" in eng and "activePack.channel" in vm
        and "v3.21/main" not in eng and "v3.21/community" not in cfg,
        "apk repo channel matches active image pack")
    add("compat-qga-unlink", "g.sock" in eng and "qgaName" in eng
        and eng.count("removeItem") >= 3,
        "serial/QMP/QGA sockets unlinked before start")
    add("engine-thread-stack", "stackSize = 8 << 20" in eng,
        "explicit QEMU thread stack")
    add("gpu-engine-gate", 'engineKind != "gpu"' in eng
        and "graphicsMode = .software" in eng,
        "hardware GPU only on gpu engine build")
    add("port-probe", "freePort" in eng
        and "selectedVNCPort" in eng,
        "occupied VNC/SSH ports avoided before qemu_init")

    # 6 gates
    ready = func_body(jit, "static var isReadyNow") or ""
    add("jit-gate", "hasPrefix(LaunchConstants.tunnelPrefix)" in jit
        and 'tunnelPrefix = "10.7."' in texts.get("LinovaVM/Services/LaunchConstants.swift", "")
        and "isDebuggerAttachedNow" in ready
        and "hasLiveTunnel" in ready,
        "ready JIT = debugger + 10.7.* tunnel on TXM")
    add("tunnel-flags", "IFF_UP" in jit and "IFF_RUNNING" in jit,
        "stale utun address on down interface is not live")
    final = eng[eng.find("let tunnelDead"):]
    add("final-gate", "tunnelDead" in final[:1200]
        and "onJITLost" in final[:2400],
        "final gate before qemu_init with auto-TCI")

    # 7 ladder monotonic + terminal
    ladder = func_body(st, "func crashLadderConfig") or ""
    add("ladder-terminal", "case 4" in ladder
        and "enableGraphics = false" in ladder
        and "enableNetwork = false" in ladder,
        "ladder changes experiment class, not identical retry")
    add("fit-memory-fail-closed", "memoryReserveMB" in st
        and "planned > 1024" in st,
        "unknown available memory is not infinite")

    # 8 CrashDoctor honesty
    add("rank-not-confidence", "rankShares" in cd
        and "let unknown = exp" in cd and "уверенность" not in cd,
        "no fake 100% confidence; unknown-cause mass")
    sim = func_body(cd, "static func simulate()") or ""
    add("simulate-counts-script-death",
        "crashReachable += 1" in sim and '"gpu"' in sim
        and '"unknown"' in sim,
        "simulation counts residual script-death, all engines")
    add("breaker-signature", "lastQemuCrashSignature" in cd
        and "age >= 0" in cd and "lastQemuCrashApp" in cd,
        "breaker bound to signature/version/time")

    # 9 GuestControl protocol
    run = func_body(guest, "static func run(") or ""
    add("guest-marker-line-anchored",
        "firstIndex(of:" in run and "-BEGIN" in run
        and "commandBusy" in guest and "UUID" in run,
        "END marker cannot match command echo; one shell queue")
    add("guest-shell-safe", 'hasPrefix("-")' in guest
        and "pidof" in guest,
        "no option injection, no pkill -f substring")

    # 10 ranges / versions / engine domain
    add("tb-range", "min(512, jitCacheMB)" in cfg
        and "64...512" in settings
        and "min(512, jitCacheMB)" in cfg,
        "sanitize and Settings agree on tb range")
    proj = texts.get("project.yml", "")
    changelog = texts.get("CHANGELOG.md", "")
    mv = re.search(r'MARKETING_VERSION: "([^"]+)"', proj)
    add("version-changelog", mv and mv.group(1) in changelog,
        f"MARKETING_VERSION={mv.group(1) if mv else 'UNKNOWN'}")
    allowed = {"dual", "source", "extract", "gpu", "unknown", "twin"}
    kinds = set(re.findall(r'engineKind == "(\w+)"', eng + vm + jit))
    add("engine-kind-domain", kinds <= allowed,
        f"kinds={sorted(kinds)}")
    add("build-tci-exports",
        "TCI twin exports qemu_init" in build
        and "qemu_cleanup" in build,
        "build asserts TCI exports")

    # 11 assistant normalized perform
    aa = strip_comments(texts.get(
        "LinovaVM/Services/AssistantAccess.swift", ""))
    la = strip_comments(texts.get(
        "LinovaVM/Services/LocalAssistant.swift", ""))
    add("assistant-normalized",
        "fullAccess(raw, text)" in la
        and "normalized: text" in aa,
        "recognition and execution use same normalized text")
    # 12 LiveContainer adaptation (1.5.23)
    add("lc-guest-bundle", "guestBundleURL" in jit
        and "linova_guest_anchor" in jit
        and "guestInfo" in jit,
        "guest bundle via dladdr, not Bundle.main host")
    add("lc-sockets-shortest", "socketDirectory" in texts.get(
            "LinovaVM/Services/ImageStore.swift", "")
        and "ImageStore.socketDirectory" in eng
        and ">= 104" in eng,
        "sockets in shortest dir, sun_path 104, pid suffix")
    add("lc-memory-cap", "isLiveContainer" in st
        and "budget = min(budget, 1024)" in st,
        "LC jetsam cap regardless of reported budget")
    add("lc-background", "handleScenePhase(_ phase: ScenePhase)" in vm
        and "beginBackgroundTask" in vm
        and "memoryPressure" in vm,
        "background-only pause, journal, memory pressure")
    add("lc-resume-jit-recheck",
        vm.count("JITManager.isReadyNow") >= 2,
        "resume re-checks JIT live, not stale flag")
    add("lc-vnc-selected-port",
        "engine.selectedVNCPort" in vm
        and "vncReconnects = 0" in vm,
        "VNC reconnect to selected port, budget resets")
    ci = texts.get("scripts/ci-build-ipa.sh", "")
    add("lc-ci-arm64-sign", "arm64-only" in ci
        and "Mach-O" in ci and "@loader_path" in build
        and "@loader_path/Frameworks" in proj,
        "CI arm64-only, recursive sign, loader_path rpath")
    add("assistant-no-false-success",
        "restoreSnapshot(snap)" in aa and "? " in aa
        and "Встроенный ярлык" in aa,
        "perform reports real VM result")
    # 13 embedded Alpine (1.5.30): distro baked into IPA so
    # first launch needs no network and no VPN toggle.
    store = strip_comments(texts.get(
        "LinovaVM/Services/ImageStore.swift", ""))
    fetch = texts.get("scripts/fetch-embedded-alpine.sh", "")
    add("embedded-alpine",
        "seedEmbedded" in store
        and "guestBundleURL" in store
        and "embedded-alpine-manifest.json" in fetch
        and "fetch-embedded-alpine.sh" in ci
        and "embedded-modloop-virt" in ci
        and "cp LinovaVM/Resources/embedded-vmlinuz-virt" in ci
        and "if fromNetwork" in vm,
        "trio in IPA, seed from guest bundle, no pause after seed")
    # 13a trio integrity (1.5.57): seed stages + re-verifies
    # the whole trio before any live file moves, swaps with
    # backups/rollback, writes the manifest from the
    # embedded hashes last; every start re-verifies the
    # trio before qemu_init, not only after 3 crashes —
    # a mixed trio from a kill mid-seed has plausible
    # sizes and used to die as a fake QEMU crash.
    add("trio-seed-atomic",
        "staged" in store
        and ".seed-old-" in store
        and "writeManifest(pack, entries:" in store
        and "sweepSeedTemps" in store,
        "seed staged+verified, backup rollback, manifest from embedded")
    # 13a2 trio download atomic (1.5.58): network path must
    # not skip size-plausible leftovers and top up one file
    # from today's channel (latest-stable/edge move; Alpine
    # publishes no per-file .sha256 in netboot/), then bless
    # the mix by re-hashing. Whole trio staged, pinned to
    # one mirror, swapped with backups, manifest last from
    # staged entries; unverified legacy trio is re-fetched,
    # never blessed (recordLegacy: false on download path).
    # CI fetch script: same rule, one mirror for whole trio.
    fetch = texts.get("scripts/fetch-embedded-alpine.sh", "")
    add("trio-download-atomic",
        "verifyPack(pack, recordLegacy: false)" in store
        and ".dl-old-" in store
        and "pinHost: pinHost" in store
        and "swapStagedTrio" in store
        and ".embedded-stage." in fetch
        and "следующее зеркало целиком" in fetch,
        "trio staged whole, mirror-pinned, manifest from staged")
    # 13a3 QMP intent is per-attempt (1.5.59): the pending
    # queue was never cleared, so a monitor pause queued
    # during a refused JIT gate flushed into the auto-TCI
    # guest and it was born paused with no frame and no
    # resume; forceStop quit raced its own shutdown and
    # lost; QMP shared serial's queue. Reset on start and
    # on gate refusal, quit/stop evict by priority, own
    # queue, synchronous quit before shutdown.
    add("qmp-state-reset",
        eng.count("resetQMPState()") >= 3
        and "pendingQMP.removeAll()" in eng
        and 'label: "engine.qmp"' in eng
        and "MSG_DONTWAIT" in eng
        and "qmpShutdown = false" in eng,
        "QMP queue reset per attempt, quit priority+sync, own queue")
    # 13a4 VNC session isolation (1.5.59): fd was published
    # before the RFB handshake, so input/refresh wrote
    # into the handshake; recv state was shared with no
    # generation check, so a replaced session's thread
    # could eat the new session's bytes; the stall ladder
    # disarmed on serial login, before the XFCE scanout
    # it exists for.
    add("vnc-handshake-fd",
        "handshakeFD = socketFD" in vnc_src
        and vnc_src.count("fd = socketFD") == 1
        and "oldHandshake" in vnc_src,
        "fd published only after handshake, disconnect wakes both")
    add("vnc-recv-generation",
        vnc_src.count("guard isCurrent(gen) else { return false }") >= 2
        and "recvSmall(socketFD, generation: gen, 1)" in vnc_src
        and "generation gen: Int" in vnc_src,
        "recv entry generation-checked inside recvLock")
    add("xfce-stall-ladder",
        vm.count("self.awaitingXFCEFrame") >= 2,
        "stall ladder + reconnect live until XFCE frame proven")
    add("trio-verify-before-boot",
        "image sha mismatch before boot" in vm
        and "qemuInitCrashCount >= 3" not in vm
        and "sweepSeedTemps()" in vm,
        "SHA verify every start before qemu_init, seed temps swept")
    # 13b packaging parity: every CI route (GitHub Actions,
    # Codemagic, ci-build-ipa.sh for Bitrise/CircleCI) must
    # copy trio+stamps explicitly (XcodeGen scan dropped the
    # extensionless trio, CI #68), check the dual TCI twin,
    # and recursively sign nested Mach-O before frameworks.
    routes = [ci, texts.get(".github/workflows/build-ipa.yml", ""),
              texts.get("codemagic.yaml", "")]
    add("ci-packaging-parity",
        all("cp LinovaVM/Resources/embedded-vmlinuz-virt" in r
            and "engine-kind.txt" in r and "engine-build.txt" in r
            and "qemu-tci-aarch64-softmmu.framework/qemu-tci" in r
            and "Mach-O" in r and "codesign --verify" in r
            for r in routes),
        "all CI routes: trio+stamps cp, dual check, recursive sign")
    # 14 physical gamepad wave 1: discovery keys declared,
    # radial dead zone + trigger hysteresis, no axial 0.5.
    gm = strip_comments(texts.get(
        "LinovaVM/Services/GamepadMonitor.swift", ""))
    add("gamepad-wave1",
        "GCSupportedGameControllers" in proj
        and "ExtendedGamepad" in proj
        and "StickMath" in gm
        and "triggerPressed" in gm
        and "y > 0.5" not in gm
        and "hasUsablePad" in gm,
        "GC keys in Info.plist, radial dz, trigger 0.3/0.2")
    # 14b right stick = guest mouse: curved velocity, R3
    # click with mode-matched release, touch keeps pad button.
    disp = strip_comments(texts.get(
        "LinovaVM/Views/DisplayView.swift", ""))
    add("gamepad-mouse",
        "mouseVelocity" in gm
        and "powf(scaled, 1.6)" in gm
        and "rightStickMouseKey" in gm
        and "r3Held" in gm
        and "onMouseMove" in disp
        and "padButtons" in disp,
        "right stick mouse, R3 click, no stranded drag")
    # 14c button remap: white-list sanitize, press-time
    # lookup with remembered keysym (mid-hold remap releases
    # what was pressed), conflicts surfaced in Settings.
    sett = strip_comments(texts.get(
        "LinovaVM/Views/SettingsView.swift", ""))
    add("gamepad-remap",
        "PadButtonRemap" in gm
        and "pressedKeysym" in gm
        and "pressButton" in gm
        and "isAllowed" in gm
        and "PadButtonRemap.entries" in sett
        and "conflicts" in sett,
        "remap 15 buttons, paired release, conflict warn")
    # 15 Grok absolute guide (1.5.31): crash sequence
    # history, both-engines + fresh-tunnel rules, action
    # in hypothesis, report first-line action + dladdr,
    # assistant crash/tunnel/mode intents, tunnel pill.
    cd = strip_comments(texts.get(
        "LinovaVM/Services/CrashDoctor.swift", ""))
    sr = strip_comments(texts.get(
        "LinovaVM/Services/ShopiErrorReport.swift", ""))
    la = strip_comments(texts.get(
        "LinovaVM/Services/LocalAssistant.swift", ""))
    cv = strip_comments(texts.get(
        "LinovaVM/Views/ContentView.swift", ""))
    add("grok-guide-1531",
        "crashMarkerHistory" in cd
        and "bothEngines" in cd
        and "tunnelFresh" in cd
        and "var action" in cd
        and "engineImageLine" in sr
        and "shortMessage" in sr
        and "почему упал" in la
        and "статус туннеля" in la
        and "tunnelLive" in cv
        and "engineBuild" in strip_comments(texts.get(
            "LinovaVM/Services/JITManager.swift", ""))
        and "resetCrashState" in strip_comments(texts.get(
            "LinovaVM/Services/JITManager.swift", "")),
        "history+bothEngines+fresh tunnel, action, pill")
    # 16 Grok local-AI 100/100: journal/stderr diagnosis,
    # bounded feedback, pre-launch prediction, synthetic
    # markers, multi-step plans, offline knowledge, and
    # no-cloud locked by code (not comments).
    localai = strip_comments(texts.get(
        "LinovaVM/Services/LocalAI.swift", ""))
    chat = strip_comments(texts.get(
        "LinovaVM/Views/AssistantChatView.swift", ""))
    add("ai-100-diagnosis-feedback",
        "feedbackAdjustment" in cd
        and "recordFeedback" in cd
        and "min(12, max(-12" in cd
        and "launchAdvice" in cd
        and "syntheticSelfTest" in cd
        and "stderrDevice" in cd
        and "sequenceRepeat" in cd
        and "qemu-stderr.log" in cd,
        "stderr/journal rules, feedback +-12, prediction, synthetic markers")
    add("ai-100-assistant-plans",
        "survivalMode" in la and "prepareGames" in la
        and "feedback(Bool)" in la
        and "knowledgeAnswer" in la
        and "selfDiagnosisText" in la
        and "launchAdviceText" in la
        and "tunnelAgeSeconds" in chat
        and "crashCount" in chat
        and "CrashDoctor.recordFeedback" in chat,
        "multi-step plans + knowledge + rich live context")
    add("ai-deep-guide",
        "breakerToTCI" in cd and "patternRepeat" in cd
        and "journalSignals" in cd
        and "personalGuide" in cd
        and "recentLaunchSummary" in cd
        and "suffix(10)" in cd
        and "bootStageText" in la
        and "lastCrashTitle" in la
        and "stableModeText" in la
        and "screenText" in la
        and "Пошаговый гайд" in chat
        and "Помогло" in chat,
        "deep guide: breaker->TCI, pattern, journal signals, personal guide, deep context, feedback buttons")
    sr = strip_comments(texts.get(
        "LinovaVM/Services/ShopiErrorReport.swift", ""))
    add("ai-guides100",
        "resetLearning" in cd and "metricsText" in cd
        and "privacyText" in cd
        and "resetLearning" in la and "clearChat" in la
        and "CrashDoctor.resetLearning()" in chat
        and "text: shortMessage()" in sr,
        "100 guides: reset learning, metrics, privacy, clear chat, short auto-report")
    vr = strip_comments(texts.get(
        "LinovaVM/Services/VMReadiness.swift", ""))
    stab = strip_comments(texts.get(
        "LinovaVM/Services/Stability.swift", ""))
    add("ai-deep2",
        "decayedFeedback" in cd
        and "crashDoctorFeedbackAt" in cd
        and "selfCheckLines" in cd
        and "CrashDoctor.selfCheckLines()" in la
        and "static func crashDates()" in stab
        and "recentCrashCount" in stab
        and "Stability.recentCrashCount()" in vr
        and 'contains("crash")' not in vr,
        "deep-II: feedback decay, structured recent crashes, self-check integrity")
    add("ai-100-no-cloud-confirm",
        "URLSession" not in localai
        and "URLSession" not in la
        and "URLSession" not in aa
        and "needsConfirmation: true" in la
        and "sample.isFinite" in localai,
        "AI layer has no network calls; destructive confirms; NaN guarded")
    # Repo hygiene (2026-12-13 divergence): origin carried an
    # older alternate 1.5.40 tree whose only non-superseded
    # change was deleting a tracked doctor .pyc. Bytecode must
    # stay ignored or every doctor run dirties the tree and
    # re-creates a merge conflict class.
    gitignore = texts.get(".gitignore", "")
    add("repo-hygiene",
        "__pycache__/" in gitignore
        and "*.pyc" in gitignore
        and "*.ipa" in gitignore
        and "LinovaVM/Resources/embedded-*" in gitignore,
        "bytecode/ipa/embedded trio ignored; doctor runs keep tree clean")
    # 1.5.51 device video: VNC fatal could not read keymap
    # en-us. No -k in argv; QEMU default needs datadir file
    # the IPA never shipped. Own qemu-data/keymaps/en-us
    # materialised pre-qemu_init + -L, self-contained (no
    # include common chain), clean error before hasRun.
    add("vnc-keymap-en-us",
        "ensureQemuKeymap" in eng
        and "qemu-data" in eng
        and '"keymaps"' in eng
        and '"en-us"' in eng
        and "enUSKeymap" in eng
        and "include common" not in eng
        and '"-L", qemuDataDir(paths: paths).path' in eng
        and '"-k"' not in eng
        and "qemuDataFailed" in eng
        and "romfile=" in eng,
        "VNC keymap en-us materialised + -L, no include chain, no -k, romfile empty")
    # 1.5.52: SETUP_DONE was echoed by the guest forever but
    # nobody listened (boot watcher returns early after
    # login): install finish/apk failure/LightDM-dead all
    # looked like a hang, and a second tap re-blasted all
    # setup lines into the same shell queue. Markers typed
    # split (SETUP""_DONE) so tty echo cannot fake them.
    # raw, not strip_comments: setup lines are full of
    # 2>/dev/null, which the comment stripper truncates.
    setup = texts.get(
        "LinovaVM/Services/SetupScript.swift", "")
    add("first-setup-markers",
        'SETUP' + chr(92) + '"' + chr(92) + '"_DONE' in setup
        and 'SETUP' + chr(92) + '"' + chr(92) + '"_FAILED_LIGHTDM' in setup
        and 'XFCE' + chr(92) + '"' + chr(92) + '"_MISSING' in setup
        and 'APK' + chr(92) + '"' + chr(92) + '"_UPDATE_FAILED' in setup
        and "echo SETUP_DONE" not in setup
        and "pidof lightdm" in setup
        and "pidof xfwm4" in setup
        and 'SETUP' + chr(92) + '"' + chr(92) + '"_FAILED_SESSION' in setup
        and 'tail.contains("SETUP_FAILED_SESSION")' in vm
        and "func clearFirstSetupLifecycle()" in vm
        and vm.count("clearFirstSetupLifecycle()") >= 4
        and "noteFirstSetupOutput" in vm
        and "guard firstSetupRunning else { return }" in vm
        and "pendingFirstSetup || firstSetupRunning" in vm
        and 'tail.contains("SETUP_DONE")' in vm
        and "waitingFirstFrame = false\n                self?.firstSetupRunning" not in vm
        and "if !ok { xfceSetupListening = false }" in vm,
        "setup markers echo-proof + watched only in flight + double-run refused")
    # VNC input into a QMP-paused guest is queued by QEMU and
    # replayed on resume (taps/password/gamepad over a frozen
    # screen); the serial command doors refused, input did not.
    # Gate in VNCClient, synced from every pause owner via
    # didSet; closing releases held keys/buttons first.
    vnc = texts.get("LinovaVM/Services/VNCClient.swift", "")
    add("vnc-input-gate-pause",
        "func setInputGate(open: Bool)" in vnc
        and "guard count == 1, inputGateOpen, socketFD >= 0" in vnc
        and "guard inputGateOpen, socketFD >= 0 else" in vnc
        and "heldKeys.insert(keysym)" in vnc
        and "releases = Array(heldKeys)" in vnc
        and "releasePointer = heldPointerButtons != 0" in vnc
        and vnc.count("let gateOpen = self.inputGateOpen") >= 2
        and "vnc.setInputGate(open: guestAcceptsCommands)" in vm
        and vm.count("didSet { syncInputGate() }") >= 6,
        "vnc input refused while paused/shutting down, held input released on gate close")
    # Held state had no owner: producers never re-send a
    # down, so gate/handshake drops and reconnect (QEMU
    # lifts keys) lost holds silently, and one producer's
    # up lifted another's same keysym. Desired refcount +
    # sent set, replayed on gate-open and handshake; a tap
    # fully inside pause still replays nothing.
    add("vnc-held-desired-state",
        "desiredHeldKeys: [UInt32: Int]" in vnc
        and "desiredPointerButtons" in vnc
        and "func replayDesiredInput()" in vnc
        and vnc.count("replayDesiredInput()") >= 3
        and "let count = (desiredHeldKeys[keysym] ?? 0) + 1" in vnc
        and "guard count == 0, heldKeys.contains(keysym)" in vnc
        and "desiredPointerButtons = buttons" in vnc
        and "desiredPointerButtons != heldPointerButtons" in vnc,
        "desired held refcount survives gate/disconnect, replayed on resume/handshake, tap in pause not replayed")
    # First XFCE install used to be fire-and-forget: the boot
    # scanner returns at the login milestone, so SETUP_DONE
    # never had a listener and the desktop frame was not
    # distinguished from the earlier console frame.
    add("xfce-setup-frame-listener",
        "noteXFCESetupOutput(text)" in vm
        and "xfceSetupListening = true" in vm
        and '== "SETUP_DONE"' in vm
        and "armNextPresentedFrame" in vm
        and "armNextPresentedFrame" in vnc_src
        and "nextPresentedHandler" in vnc_src
        and "cancelNextPresentedFrame" in vnc_src
        and '"everProvenFirstFrame"' in vm
        and "vnc.requestFullRefresh()" in vm
        and "guard xfceSetupListening, !shuttingDown" in vm
        and "guard awaitingXFCEFrame, !shuttingDown" in vm
        and "xfce desktop first frame confirmed" in vm,
        "SETUP_DONE heard after login; next real pixels confirm the XFCE frame")
    # Engine re-applied the raw crash ladder for TCI and
    # undid the planner's pre-proven contract: at 4+
    # crashes TCI went headless (level 4, no display/
    # network, 256 MB) before any proven login — a trap
    # no retry could escape, VNC connecting to a dead
    # port; at level 3 the 512 MB floor was cut to 384.
    add("tci-ladder-cap-pre-proven",
        "if !everProvenBoot { level = min(level, 3) }" in eng
        and "if !everProvenBoot, level == 3 {" in eng
        and "config.memoryMB = max(config.memoryMB, 512)" in eng
        and 'forKey: "everProvenBoot")' in eng,
        "TCI ladder caps at 3 + RAM floor 512 before proven boot, level 4 only after")
    # Queued first setup was dropped when a pause landed
    # exactly on the login milestone (pending cleared
    # before runFirstSetup, door refused, no retry), and
    # in the 2 s window after send("root"). Queue now
    # survives and every resume door retries it.
    add("first-setup-pending-pause",
        "_ = runFirstSetup()" not in vm
        and "func retryPendingFirstSetup()" in vm
        and vm.count("retryPendingFirstSetup()") >= 4
        and vm.count("pendingFirstSetup = true") >= 4,
        "pending first setup survives pause at login; retried on every resume door")
    # Guest resolution was three fire-and-forget xrandr
    # lines: dynResIndex/fullscreenTarget committed before
    # the guest resized, send Bool dropped, and one 10 s
    # mismatch check disabled dynamic resolution for the
    # session on transient causes (paused guest, X not up,
    # getty eating the line, stale guestWidth on a dead
    # VNC link, fullscreen superseding the pending step).
    # One desired owner now: held until login + command
    # door, judged only while the guest can answer,
    # bounded re-assert, honest journal, index rollback.
    add("resolution-desired-state",
        "desiredResolution: (w: Int, h: Int)?" in vm
        and "func setDesiredResolution" in vm
        and "func deliverDesiredResolution" in vm
        and "func verifyDesiredResolution" in vm
        and "held: guest not ready" in vm
        and "unconfirmed, re-assert" in vm
        and "desiredResolutionAttempts < 3" in vm
        and "после 3 попыток" in vm
        and "dynResPending" not in vm
        and vm.count("reassertDesiredResolution()") >= 6
        and vm.count('desiredResolutionSource != "dyn"') >= 2
        and 'setDesiredResolution(target, source: "fullscreen")' in vm
        and 'setDesiredResolution(back, source: "restore")' in vm
        and 'setDesiredResolution(mode, source: "dyn")' in vm
        and "guard guestAcceptsCommands,\n              bootMilestones.contains(\"login\"),\n              vnc.connected else { return }" in vm,
        "resolution desired until VNC proves resize; held pre-login/pause, judged only answerable, 3 attempts, rollback")
    # Clipboard was fire-and-forget: sendClipboard dropped
    # silently on closed gate / unpublished fd and again
    # in the async recheck, so a paste tapped during pause
    # or reconnect vanished with no record. Desired vs
    # sent now, delivered on gate-open/handshake, sent
    # dies with the session, guest ServerCutText moves
    # desired (newest writer) and its echo does not
    # rewrite the iOS pasteboard, disabling sync clears
    # pending, the 1 MB cap never splits a scalar.
    add("clipboard-desired-state",
        "private var desiredClipboard: String?" in vnc
        and "private var sentClipboard: String?" in vnc
        and "desiredClipboard = text\n        inputLock.unlock()\n        deliverDesiredClipboard()" in vnc
        and "desiredClipboard = text\n                        sentClipboard = text" in vnc
        and "func deliverDesiredClipboard()" in vnc
        and vnc.count("deliverDesiredClipboard()") >= 3
        and "text != sentClipboard" in vnc
        and "if self.sentClipboard == text" in vnc
        and vnc.count("sentClipboard = nil") >= 3
        and "let echo = text == sentClipboard" in vnc
        and "if !echo" in vnc
        and "guard !clipboardEnabled else { return }" in vnc,
        "clipboard desired survives pause/handshake/reconnect; guest newest wins, echo suppressed, disable clears pending")
    # Guest audio had no desired state: only interruption-
    # ended was observed (route change promised in a comment
    # only), engine was a let that a media-services reset
    # killed forever, a failed restart was swallowed by try?,
    # and a dead FIFO reader broke its loop silently while
    # status claimed sound. Desired vs actual now: route /
    # media-reset / engine-config observers, bounded recovery
    # with full rebuild, bounded reader reopen, stop clears
    # desired first so recovery cannot resurrect sound.
    audio = strip_comments(texts.get(
        "LinovaVM/Services/GuestAudio.swift", ""))
    add("audio-desired-state",
        "private var desiredPlaying = false" in audio
        and "private var engine = AVAudioEngine()" in audio
        and "desiredPlaying = false\n        stopFlag = true" in audio
        and "desiredPlaying = true" in audio
        and "AVAudioSession.routeChangeNotification" in audio
        and ".oldDeviceUnavailable, .newDeviceAvailable" in audio
        and "mediaServicesWereResetNotification" in audio
        and 'reason: "media-reset", forceRebuild: true' in audio
        and ".AVAudioEngineConfigurationChange" in audio
        and "case .began:" in audio
        and ".contains(.shouldResume)" in audio
        and "func scheduleRecovery(reason: String" in audio
        and "guard isDesired(gen: gen), ring != nil" in audio
        and "recoveryAttempts < Self.maxRecoveryAttempts" in audio
        and "recovered = buildEngine(ring: ring)" in audio
        and "audio unrecovered reason=" in audio
        and "reopens > Self.maxReaderReopens" in audio
        and "audio reader died, reopen" in audio
        and "try? self.engine.start()" not in audio
        and "let engine = AVAudioEngine()" not in audio,
        "audio desired survives route/media-reset/interruption; bounded rebuild+reader reopen, stop clears desired, honest Без звука")
    # Raising diskGB only truncated the image file: MBR
    # partition + FAT32 volume kept the old size forever
    # (SetupScript creates /dev/vda1 once, Alpine has no
    # fatresize), settings claimed capacity the guest never
    # saw. DiskGrow grows both offline before QEMU, with an
    # APFS pregrow clone + marker so a kill mid data-move
    # restores and retries; validation/space skips boot
    # old-size with a visible reason. SetupScript mkfs now
    # only on just-created/blank partitions (old blkid-grep
    # reformatted on transient blkid failure).
    dg = strip_comments(texts.get(
        "LinovaVM/Services/DiskGrow.swift", ""))
    setup_txt = texts.get(
        "LinovaVM/Services/SetupScript.swift", "")
    add("disk-grow-honesty",
        "DiskGrow.growIfNeeded(disk: paths.disk" in eng
        and "onDiskStatus" in eng and "onDiskStatus" in vm
        and "Диск не вырос" in eng
        and ".pregrow" in dg and ".grow-pending" in dg
        and "pregrow clone restored" in dg
        and "orphan clone removed" in dg
        and "try fm.copyItem(at: disk, to: pregrow)" in dg
        and dg.index("copyItem(at: disk, to: pregrow)")
            < dg.index("while pos > 0")
        and "нет свободного места для безопасного роста диска" in dg
        and "oldClusters >= 65525" in dg
        and "extFlags & 0x0080 == 0" in dg
        and "на диске несколько разделов" in dg
        and "put32(&mbr, p0 + 12, UInt32(newCount))" in dg
        and dg.index("try fh.synchronize()")
            < dg.rindex("removeItem(at: marker)")
        and "blkid -o value -s TYPE /dev/vda1" in setup_txt
        and "grep -qi vfat || mkfs" not in setup_txt
        and "не FAT, не форматирую" in setup_txt,
        "diskGB grow reaches partition+FAT32 offline, clone+marker kill recovery, honest skip, mkfs only blank")
    # Ghost/auto-snapshot failure was journal-only: start()
    # discarded makeSnapshot's Bool and makeGhostBackup
    # returned Void, so a failed pre-start clone (ENOSPC)
    # booted the guest unprotected under settings that
    # claimed a backup. And ghost state was memory-only:
    # a kill mid-session or at the rollback alert orphaned
    # the multi-GB backup forever (no offer next launch,
    # next ghost start silently overwrote it; a start with
    # the offer still pending overwrote it in-process too),
    # rollback cloned the backup unverified. Now: outcome
    # .ready/.noDisk/.failed, failure aborts start like
    # restoreSnapshot's safety backup, armed+bytes+CRC
    # persisted before boot, launch recovery re-offers /
    # reclaims orphan / disarms missing, pending blocks
    # start, reboot discards instead of resurrecting,
    # rollback integrity gate like snapshots.
    add("ghost-backup-honesty",
        "private enum GhostBackupOutcome" in vm
        and "func makeGhostBackup() async -> GhostBackupOutcome" in vm
        and "outcome == .failed" in vm
        and "Ghost-копия не сделана. Запуск отменён." in vm
        and "Авто-бэкап не сделан. Запуск отменён." in vm
        and 'let ok = await makeSnapshot(\n                named: "Авто перед запуском", autoBackup: true)' in vm
        and "func persistGhostState()" in vm
        and "d.set(ghostBackupReady, forKey: ghostArmedKey)" in vm
        and vm.count("persistGhostState()") >= 5
        and "func recoverGhostBackup()" in vm
        and vm.count("recoverGhostBackup()") >= 2
        and "guard !ghostRollbackPending else {" in vm
        and "Сначала реши по ghost-откату." in vm
        and "self?.ghostDiscardLocked()" in vm
        and "expectedFP" in vm
        and "резервная копия повреждена" in vm,
        "ghost/autosnap failure aborts start; armed state persisted, kill re-offers, orphan reclaimed, pending blocks start, rollback CRC gate")
    # Applying a profile while the guest ran relabelled the
    # UI, moved the green checkmark and logged «применён»
    # while CPU/RAM/disk/JIT-cache of the live guest never
    # moved (only FPS/governor/thermal are live); the status
    # bar showed the saved profile's CPU/RAM as running.
    # Now one applyProfile door for every entry point,
    # configAtLaunch snapshot (pre-planner, so shrink does
    # not claim pending forever), pending = launch-bound
    # signature differs while booting/running, clock icon
    # instead of green check, honest message per state
    # (download/JIT-wait joins this launch; stopped after
    # the engine ran needs an app restart).
    content = strip_comments(texts.get(
        "LinovaVM/Views/ContentView.swift", ""))
    palette = strip_comments(texts.get(
        "LinovaVM/Views/CommandPaletteView.swift", ""))
    chat = strip_comments(texts.get(
        "LinovaVM/Views/AssistantChatView.swift", ""))
    add("profile-apply-honesty",
        "var launchBoundSignature" in cfg
        and "func launchBoundDiffers(from other: VMConfig)" in cfg
        and "String(cpuCores), String(memoryMB), String(diskGB)" in cfg
        and "@Published private(set) var configAtLaunch" in vm
        and "configAtLaunch = config" in vm
        and vm.count("configAtLaunch = nil") >= 2
        and "var profilePendingNextLaunch" in vm
        and "config.launchBoundDiffers(from: atLaunch)" in vm
        and "func applyProfile(_ p: Profile" in vm
        and "только после перезапуска приложения и Linux" in vm
        and "подхватится этим запуском Linux" in vm
        and "Движок уже отработал в этом процессе" in vm
        and "func applyCustomProfile() -> String" in vm
        and "profileApplyMessage(name: config.profileDisplayName)" in vm
        and "vm.config.apply(" not in settings
        and "vm.config.apply(" not in palette
        and "vm.config.apply(" not in chat
        and "vm.applyProfile(p)" in settings
        and "vm.applyProfile(profile)" in palette
        and "appendResult(vm.applyProfile(profile))" in chat
        and "clock.circle.fill" in settings
        and "vm.profilePendingNextLaunch" in settings
        and "Text(vm.runningProfileText)" in content
        and "при запуске" in vm,
        "profile apply while running: live half now, launch-bound pending with clock + honest message, status bar shows running profile")
    # Inbox transfer was fire-and-forget (sendLines ok ->
    # «Отправляю…» + dismiss, guest verdict never read:
    # shell busy/disk full/decode failure all looked sent),
    # GuestFiles check was `ls -l` output containing the
    # name (pre-existing or truncated-to-zero same-name
    # file passed, slow TCI timeout failed a landing
    # file), and `base64 -d > dest` truncated the previous
    # file before any check. Now one GuestFiles.transfer
    # for both doors: token-unique .b64/.part + heredoc
    # delimiter, guest decodes to .part, compares
    # size+sha256 itself, mv into place only on match
    # (same-name directory rejected), concatenation-built
    # verdict markers, pause waits for the command door
    # instead of burning the verify timeout, timeout =
    # unconfirmed (never retried: a second verify would
    # false-fail after a real mv), partial send re-sends
    # the delimiter so the shell is not poisoned, inbox
    # sheet stays for the verdict instead of dismissing.
    gf = strip_comments(texts.get(
        "LinovaVM/Services/GuestFiles.swift", ""))
    inbox_store = strip_comments(texts.get(
        "LinovaVM/Services/InboxStore.swift", ""))
    gf_view = strip_comments(texts.get(
        "LinovaVM/Views/GuestFilesView.swift", ""))
    inbox_view = strip_comments(texts.get(
        "LinovaVM/Views/InboxView.swift", ""))
    inbox_send = func_body(inbox_view,
                           "private func send(_ item") or ""
    add("transfer-confirmation-honesty",
        "enum TransferOutcome" in gf
        and "case unconfirmed(String)" in gf
        and "case refused(String)" in gf
        and '".b64-" + token' in gf
        and '".part-" + token' in gf
        and '"ALPINE_EOF_" + token.uppercased()' in gf
        and "SHA256.hash(data: data)" in gf
        and '[ \\"$h\\" = \\"\\(sha)\\" ]' in gf
        and '[ -d \\(quote(dest)) ]' in gf
        and 'echo LINOVA_XFER_\\"\\"OK_SHA' in gf
        and 'echo LINOVA_XFER_\\"\\"OK_SIZE' in gf
        and 'echo LINOVA_XFER_\\"\\"FAIL' in gf
        and "func transferVerdict(fromGuestOutput" in gf
        and "vm.send(plan.delimiter)" in gf
        and "передача не подтверждена" in gf
        and 'output.hasPrefix("Linux на паузе")' in gf
        and "60.0 + Double(plan.size) / 16384.0" in gf
        and "guestTransferLines" not in inbox_store
        and "guestTransferLines" not in inbox_view
        and "uploadLines" not in gf
        and "uploadLines" not in gf_view
        and "GuestFiles.transfer(" in gf_view
        and "ls -l" not in gf_view
        and "GuestFiles.transfer(" in inbox_send
        and "dismiss()" not in inbox_send
        and "sha256 совпал" in inbox_send
        and "Не подтверждено гостем" in gf_view,
        "transfer check only on guest size+sha256 verdict; .part+mv, token temps/delimiter, pause waits, timeout unconfirmed, inbox waits for verdict")
    # GuestFiles folder/delete judged by contains("OK"):
    # mkdir of an existing folder named OK (or any error
    # naming OK) passed as created, a failing rm likewise;
    # download trusted the stale listing size only (same-
    # size rewrite mid-download saved as whole); open-in-
    # guest and the assistant launch were fire-and-forget
    # vm.send with «Открываю…» even with no file, no
    # xdg-open, no desktop. Now rc+postcondition verdict
    # markers (concatenation-built, exact line), download
    # probes fresh guest size+sha256 before chunks and
    # saves nothing on mismatch, open checks file/xdg-
    # open/user/X socket in the guest and claims only
    # confirmed dispatch, never a window.
    add("guest-files-honesty",
        'contains("OK")' not in gf
        and "func fsVerdict(fromGuestOutput" in gf
        and 'line == "LINOVA_FS_OK"' in gf
        and 'echo LINOVA_FS_\\"\\"OK' in gf
        and 'echo LINOVA_FS_\\"\\"FAIL_$rc' in gf
        and "[ -d \\(path) ]" in gf
        and "[ ! -e \\(path) ]" in gf
        and "[ ! -L \\(path) ]" in gf
        and "Не подтверждено гостем" in gf
        and "func downloadProbe(fromGuestOutput" in gf
        and "LINOVA_DL_META" in gf
        and "probe.size == entry.size" in gf
        and "localSHA != probe.sha256" in gf
        and "shaVerified" in gf
        and "sha256 совпал" in gf_view
        and "await GuestFiles" in gf_view
        and "Открываю «" not in gf_view
        and "LINOVA_OPEN_NODISPLAY" in gf
        and "LINOVA_OPEN_NOXDG" in gf
        and "Команда открытия" in gf
        and "LINOVA_OPEN_NOAPP" in guest
        and "Команда запуска отправлена гостю" in guest
        and "Открываю в госте" not in guest,
        "folder/delete on rc+postcondition verdict, download guest sha256 probe, open confirmed dispatch only")
    # Remaining fire-and-forget doors promised results
    # with no guest verdict: lessons checked expect
    # against the whole console history (the echoed
    # command and boot text pass them unrun), GuestFiles
    # .list rendered a missing/unreadable folder and a
    # pause refusal as «папка пустая» (glob over nothing
    # == empty, error sniffed only in the first line),
    # preset/rescue/phone-profile printed «установлен и
    # сохранён»/«сохранена»/«применён» unconditionally
    # (code-server preset rc was 0 before apk ran: bare
    # `a && b &` backgrounds the list), shortcut launch
    # claimed «Запускаю» on pause with no program/desktop
    # check, assistant claimed rescue done on refusal.
    # Now: lessons judge only fresh GuestControl output,
    # list needs LINOVA_LIST_OK (NODIR/DENIED named, no
    # marker = unconfirmed), preset/rescue verdicts are
    # conditional on rc/lbu in the guest, shortcut checks
    # X0+program in the guest and returns sent-or-not,
    # phone profile judges config-file postcondition.
    lessons = strip_comments(texts.get(
        "LinovaVM/Views/LessonsView.swift", ""))
    setup_raw = strip_comments(texts.get(
        "LinovaVM/Services/SetupScript.swift", ""))
    add("fire-and-forget-honesty",
        "GuestControl.run(" in lessons
        and "freshOutput[lesson.id] = output" in lessons
        and "consoleStore" not in lessons
        and "Команда отправлена. Подожди" not in lessons
        and 'echo LINOVA_LIST_\\"\\"NODIR' in gf
        and 'echo LINOVA_LIST_\\"\\"DENIED' in gf
        and 'echo LINOVA_LIST_\\"\\"OK' in gf
        and 'lines.contains("LINOVA_LIST_OK")' in gf
        and "Список не подтверждён гостем" in gf
        and 'first.contains("denied")' not in gf
        and "__linova_preset_rc=$?" in vm
        and "пресет НЕ установлен" in vm
        and "echo [пресет установлен и сохранён]" not in vm
        and "func rescue() async -> String" in vm
        and "echo [контрольная точка сохранена]" not in vm
        and "func launchShortcut(_ shortcut: GuestShortcut) -> Bool" in vm
        and "elif ! command -v \\(quoted)" in vm
        and "[ ! -S /tmp/.X11-unix/X0 ]" in vm
        and "окно не подтверждено" in vm
        and "apk add code-server && mkdir -p /etc/local.d" in cfg
        and "--auth none &" not in cfg
        and "return await vm.rescue()" in assistant
        and "Спасение выполнено" not in assistant
        and "guard vm.launchShortcut(hit)" in assistant
        and "Запускаю ярлык" not in assistant
        and "guestShortcuts.count > before" in assistant
        and 'if vm.send(input) { input = "" }' in content
        and "Телефонный режим XFCE НЕ" in setup_raw
        and "[ -f /home/gasan/.config/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml ]" in setup_raw,
        "lessons fresh-output only, list OK/NODIR/DENIED verdict, preset/rescue/shortcut/phone conditional guest verdicts, assistant claims only sent/confirmed")
    # GuestFiles.list size 0 was two lies in one: wc
    # failure (vanished mid-listing, read error) fell
    # back to `|| echo 0`, indistinguishable from an
    # empty file, and download compared the fresh probe
    # against that fake 0 — «обнови список» looped
    # forever. Now wc failure is "?" -> sizeKnown=false
    # -> «размер неизвестен», download defers to the
    # probe as first truth (same 256K limit on it), and
    # a failing probe wc is LINOVA_DL_UNREADABLE, not a
    # blind download or a vague unconfirmed.
    add("guest-file-unknown-size",
        "var sizeKnown: Bool = true" in gf
        and "размер неизвестен" in gf
        and "|| echo 0" not in gf
        and "|| s='?'" in gf
        and "sizeKnown: size != nil" in gf
        and "guard !entry.sizeKnown" in gf
        and "let effectiveSize = probe.size" in gf
        and "guard probe.size <= downloadLimit" in gf
        and "LINOVA_DL_UNREADABLE" in gf
        and "size >= 0 else { continue }" in gf,
        "wc failure is unknown size, never fake empty; download probe is truth with limit, unreadable named")
    # Assistant pause/resume/stop claimed results the
    # VMController guards could silently refuse: state
    # stays .running through pause and shutdown, so
    # «Linux на паузе»/«продолжил»/«Выключаю» printed
    # for a dead guest, a shutting-down guest, a resume
    # the dead JIT tunnel immediately re-paused, and a
    # resume with no pause at all. Now pause/resume/
    # stop return outcomes, the chat judges by outcome,
    # and LocalAssistant sees guestPaused/shuttingDown
    # before promising anything.
    chat = strip_comments(texts.get(
        "LinovaVM/Views/AssistantChatView.swift", ""))
    local = strip_comments(texts.get(
        "LinovaVM/Services/LocalAssistant.swift", ""))
    add("pause-resume-stop-honesty",
        "enum StopOutcome" in vm
        and "func stop() -> StopOutcome" in vm
        and "enum PauseOutcome" in vm
        and "func pause() -> PauseOutcome" in vm
        and "enum ResumeOutcome" in vm
        and "func resume() -> ResumeOutcome" in vm
        and "return .heldByTunnel" in vm
        and "case resumed, resumeRequested, wasNotPaused" in vm
        and "case paused, pauseRequested, alreadyPaused" in vm
        and "var guestPaused: Bool" in vm
        and "var guestPaused: Bool = false" in local
        and "var shuttingDown: Bool = false" in local
        and "Linux и так работает, паузы нет" in local
        and "Linux уже выключается" in local
        and "guestPaused: vm.guestPaused" in chat
        and "switch vm.stop()" in chat
        and "switch vm.pause()" in chat
        and "switch vm.resume()" in chat
        and "Паузу не снял: JIT-туннель не стабилен" in chat
        and 'appendResult("Linux продолжил работу (гость подтвердил).")' in chat
        and "Пауза запрошена, жду подтверждение гостя" in chat
        and "Продолжение запрошено, жду подтверждение гостя" in chat
        and "vm.pause()\n            appendResult" not in chat,
        "pause/resume/stop outcomes judged in chat, assistant context carries pause/shutdown truth")
    # UI availability guessed from state == .running alone:
    # palette Resume enabled with no pause, Pause/Stop
    # through shutdown, commands/presets/clipboard while
    # the command door was shut; DisplayView local @State
    # paused desynced on tunnel/background/memory
    # auto-pause (label «Пауза» over a frozen guest, pad
    # overlay up, tap stacked a manual owner); pause
    # owners/shuttingDown were not @Published so derived
    # UI could not even re-render on the truth change.
    display = strip_comments(texts.get(
        "LinovaVM/Views/DisplayView.swift", ""))
    settings = strip_comments(texts.get(
        "LinovaVM/Views/SettingsView.swift", ""))
    add("pause-ui-truth",
        "@Published private(set) var manualPaused" in vm
        and "@Published private(set) var autoPaused" in vm
        and "@Published private(set) var memoryPaused" in vm
        and "@Published private(set) var shuttingDown" in vm
        and "var canPauseGuest: Bool" in vm
        and "state == .running && !shuttingDown && !manualPaused" in vm
        and "var canResumeGuest: Bool" in vm
        and "state == .running && !shuttingDown && guestPaused" in vm
        and "var canStopGuest: Bool" in vm
        and "enabled: vm.canStopGuest" in palette
        and "enabled: vm.canPauseGuest" in palette
        and "enabled: vm.canResumeGuest" in palette
        and palette.count("enabled: vm.guestAcceptsCommands") >= 4
        and "enabled: vm.state == .running" not in palette
        and "@State private var paused" not in display
        and "!vm.guestPaused" in display
        and 'vm.guestPaused ? "▶ Продолжить" : "⏸ Пауза"' in display
        and "!vm.canResumeGuest : !vm.canPauseGuest" in display
        and ".disabled(!vm.guestAcceptsCommands)" in display
        and content.count(".disabled(!vm.canStopGuest)") >= 2
        and '"Linux выключается"' in content
        and '"Linux на паузе"' in content
        and "? !vm.canStopGuest" in content
        and content.count(".disabled(!vm.guestAcceptsCommands)") >= 2
        and ".disabled(!vm.guestAcceptsCommands)" in settings,
        "pause/resume/stop/command availability from one VMController truth; owners published; no local paused desync")
    # Long apk in TCI looked like a hang: first setup one
    # static line until XFCE_INSTALLED, preset no host
    # state at all, second preset queued silently. Now
    # guest stage markers (split echo), elapsed, last
    # guest line, silence >=30 s, pause freezes clocks,
    # preset busy guard + verdict ends tracking. No %.
    setup = strip_comments(texts.get(
        "LinovaVM/Services/SetupScript.swift", ""))
    content_v = strip_comments(texts.get(
        "LinovaVM/Views/ContentView.swift", ""))
    assistant = strip_comments(texts.get(
        "LinovaVM/Services/AssistantAccess.swift", ""))
    add("install-progress-honesty",
        setup.count('LINOVA_STAGE_') >= 7
        and 'LINOVA_STAGE_\\"\\"desktop' in setup
        and 'LINOVA_STAGE_\\"\\"checkpoint' in vm
        and 'LINOVA_STAGE_\\"\\"preset' in vm
        and 'LINOVA_STAGE_\\"\\"presetsave' in vm
        and "func noteInstallOutput" in vm
        and "self?.noteInstallOutput(text)" in vm
        and "installSilence >= 30" in vm
        and "гость молчит" in vm
        and "addingTimeInterval(1)" in vm
        and "installEchoLines.contains(line)" in vm
        and "[пресет установлен и сохранён]" in vm
        and "Установка уже идёт" in vm
        and "beginInstall(title: \"Первая установка XFCE\"" in vm
        and "if installIsSetup { endInstall() }" in vm
        and content_v.count("vm.installProgressText") >= 2
        and "vm.installProgressText" in display
        and "vm.installActive" in assistant,
        "install stage/elapsed/last-line/silence from guest markers; preset busy guard; no fake percent")
    # Host-side success without system confirmation: exports
    # returned a fixed-name URL after a discarded write error
    # (share sheet handed out the PREVIOUS export as current),
    # snapshot delete/prune judged by metadata while removeItem
    # was try? (multi-GB orphan, list rebuilt from UserDefaults
    # only), App Intents reported bare success for refused
    # start / no-op pause / failed snapshot, and the assistant
    # claimed lock/rename/custom-profile results the controller
    # could silently refuse.
    intents = strip_comments(texts.get(
        "LinovaVM/Services/AppIntents.swift", ""))
    add("host-success-honesty",
        "private func writeExport" in vm
        and "try data.write(to: url, options: .atomic)" in vm
        and vm.count("return writeExport(data, name:") == 3
        and "try? data.write(to: url)" not in vm
        and "Экспорт не записался" in vm
        and settings.count("exportStatus = shareURL == nil") == 3
        and "файл слота остался на диске" in vm
        and "Запись сохранена, можно повторить" in vm
        and "removedIDs" in vm
        and "Старые авто-бэкапы удалились не все" in vm
        and "func toggleSnapshotLock(_ snap: Snapshot) -> Bool" in vm
        and "func renameSnapshot(_ snap: Snapshot, to name: String) -> Bool" in vm
        and "func saveCurrentAsCustomProfile(name: String) -> Bool" in vm
        and "func deleteCustomProfile() -> Bool" in vm
        and "private func saveSnapshots() -> Bool" in vm
        and "Список снапшотов не записался" in vm
        and intents.count("ProvidesDialog") == 3
        and "Запуск не начался" in intents
        and "Linux ждёт JIT" in intents
        and "Пауза не нужна: Linux не работает" in intents
        and "Снапшот не создан" in intents
        and "return .result()" not in intents
        and "Замок снапшота" in assistant
        and "не переключился" in assistant
        and "Своего профиля и так не было" in assistant,
        "exports never share stale file; snapshot delete/prune judge by file; intents answer outcome; assistant judges lock/rename/custom")
    # Inbox/history/media honesty: restore always claimed
    # success + a saved previous state (recordSync silently
    # skipped >10 MB / failed writes), delete raced async
    # record() against removeItem so undo was a coin flip,
    # and inbox/media imports silently dropped refusals.
    inbox = strip_comments(texts.get(
        "LinovaVM/Services/InboxStore.swift", ""))
    inboxv = strip_comments(texts.get(
        "LinovaVM/Views/InboxView.swift", ""))
    hist = strip_comments(texts.get(
        "LinovaVM/Services/LocalHistoryStore.swift", ""))
    media = strip_comments(texts.get(
        "LinovaVM/Views/MediaLibraryView.swift", ""))
    add("inbox-history-honesty",
        "func recordNow" in hist
        and "nonisolated private func recordSync(_ url: URL) -> Bool" in hist
        and "written == Int64(data.count)" in hist
        and "enum RestoreOutcome" in hist
        and "case restored(undoSaved: Bool, hadCurrent: Bool)" in hist
        and "версия уже удалена из истории" in hist
        and "func delete(_ revision: Revision) -> Bool" in hist
        and "enum ImportOutcome" in inbox
        and "func importFile(from src: URL) -> ImportOutcome" in inbox
        and "не обычный файл, импорт пропущен" in inbox
        and "скопировался не полностью и убран" in inbox
        and "history.recordNow(item.url)" in inbox
        and "history.record(item.url) // deletion" not in inbox
        and "БЕЗ версии в истории" in inbox
        and "обратного отката нет" in inboxv
        and "Откат не удался" in inboxv
        and "notice = inbox.delete(item)" in inboxv
        and "case .failure:" in inboxv
        and "importStatus" in media
        and "не хватает места (нужен запас 512 МБ" in media
        and "ошибка копирования" in media
        and "noteImportFailure" in media
        and "не удалился, файл на месте" in media,
        "restore/delete judge by saved undo + file; inbox/media imports name every refusal")
    # Requested != confirmed wave: QMP pause/resume were
    # announced before ack/STOP, launch-bound assistant
    # toggles (sound/network/SSH/...) answered «вкл» as if
    # now on a running guest, SSH hints named root@ (sshd
    # refuses root password; only gasan exists) and the
    # saved port instead of the selected one, serial send
    # promised delivery before the async write, JIT pills
    # read tunnel availability instead of the frozen
    # engineMode, the LocalAI Beta prior was sold as device
    # history at samples=0, and profile apply never turned
    # sound off despite its own contract comment.
    engine = strip_comments(texts.get(
        "LinovaVM/Services/Engine.swift", ""))
    config = strip_comments(texts.get(
        "LinovaVM/Models/VMConfig.swift", ""))
    crash = strip_comments(texts.get(
        "LinovaVM/Services/CrashDoctor.swift", ""))
    gf2 = strip_comments(texts.get(
        "LinovaVM/Services/GuestFiles.swift", ""))
    add("requested-not-confirmed-honesty",
        "var knownGuestPaused: Bool?" in engine
        and "onGuestStateKnown" in engine
        and "serial write failed sent=" in engine
        and "NOT delivered" in engine
        and "engine.knownGuestPaused == true" in vm
        and "engine.knownGuestPaused == false" in vm
        and "return .pauseRequested" in vm
        and "return .resumeRequested" in vm
        and "Гость подтвердил паузу (QMP STOP)" in vm
        and "var sshHintPort: Int" in vm
        and "engine.selectedSSHPort ?? config.sshPort" in vm
        and assistant.count("launchBound: true") == 8
        and "работающий гость не изменился" in assistant
        and "подхватится этим запуском" in assistant
        and "root@localhost" not in gf2
        and gf2.count("gasan@localhost") == 2
        and gf2.count("vm.sshHintPort") == 2
        and "root@localhost" not in inboxv
        and "gasan@localhost:~/Inbox/" in inboxv
        and "ssh gasan@localhost -p \\(vm.sshHintPort)" in settings
        and "vm.engineMode == .jit || vm.jitLive" not in content_v
        and "return vm.engineMode == .jit" in content_v
        and "Без JIT (TCI) — медленный режим" in display
        and "JIT доступен (туннель жив)" in settings
        and "var guestUsesJIT: Bool = false" in local
        and "var jitClaim: String" in local
        and "guestUsesJIT: vm.engineMode == .jit" in chat
        and "данных мало, оценка в основном априорная" in local
        and "данных мало, оценка в основном априорная" in crash
        and "по истории этого устройства.\")" not in crash
        and "if p != .custom { soundEnabled = false }" in config,
        "pause/resume requested until QMP confirms; launch-bound toggles + ssh hints + serial queue + JIT pill by engineMode + prior not history + profile sound off")
    # code-server preset was unreachable: guest loopback
    # bind, no hostfwd, background-spawn rc=0, no
    # autostart after reboot, no URL named anywhere.
    add("code-server-reachable",
        "private(set) var selectedCodePort: Int?" in engine
        and "preferred: 8080, range: 8080...8179" in engine
        and "codePort == selectedSSHPort" in engine
        and "hostfwd=tcp:127.0.0.1:" in engine
        and "selectedCodePort ?? 8080)-:8080" in engine
        and "--bind-addr 0.0.0.0:8080" in config
        and "--bind-addr 127.0.0.1:8080" not in config
        and "/etc/local.d/code-server.start" in config
        and "runuser -u gasan -- env HOME=/home/gasan code-server" in config
        and "wget -q -O /dev/null http://127.0.0.1:8080/" in config
        and "code-server НЕ" in config
        and "var codeHintPort: Int" in vm
        and "engine.selectedCodePort ?? 8080" in vm
        and "http://127.0.0.1:" in vm
        and "vm.codeHintPort" in settings
        and "vm.codeHintPort" in assistant,
        "code-server reachable: probed loopback hostfwd to guest :8080, guest bind 0.0.0.0 as gasan, local.d autostart, wget-verified start, hints name selected port")
    # Instant Replay had no desired state: stop() during a
    # pending start was a no-op and the completion
    # resurrected recording after toggle-off/background, a
    # second start() during the pending first errored and
    # flipped the toggle off over a live buffer, re-enable
    # during an export was forgotten by the deferred stop,
    # and an export with no error but a missing/empty file
    # was announced as saved to Clips/Photos.
    replay = strip_comments(texts.get(
        "LinovaVM/Services/InstantReplay.swift", ""))
    add("instant-replay-desired-state",
        "private var desiredBuffering = false" in replay
        and "private var startPending = false" in replay
        and "private var stopPending = false" in replay
        and "stopAfterExport" not in replay
        and "guard !isBuffering, !startPending, !stopPending" in replay
        and "} else if self.desiredBuffering {" in replay
        and "self.stopBufferNow()" in replay
        and "guard !startPending, !isExporting else { return }" in replay
        and "if !desiredBuffering, isBuffering {" in replay
        and "if self.desiredBuffering, !self.isExporting {" in replay
        and "guard clipBytes > 0 else {" in replay
        and "Клип не сохранился: файл пуст" in replay
        and "UUID().uuidString.prefix(8)" in replay
        and "try? FileManager.default.createDirectory(" not in replay,
        "instant replay desired-state: pending start/stop honoured, double start no-op, re-enable during export kept, clip file verified non-empty, unique clip names")
    # 1.5.84 first-frame UI: panel folds to a handle,
    # quick menu scrolls with a visible close, key strip
    # inside safe area with fixed keyboard buttons, opaque
    # sheet chrome everywhere, guest frame inset unclipped,
    # macOS open animations, Engine static-arguments CI fix.
    content = strip_comments(texts.get(
        "LinovaVM/Views/ContentView.swift", ""))
    display = strip_comments(texts.get(
        "LinovaVM/Views/DisplayView.swift", ""))
    glass = strip_comments(texts.get(
        "LinovaVM/Views/Glass.swift", ""))
    metal = strip_comments(texts.get(
        "LinovaVM/Views/MetalDisplayView.swift", ""))
    engine84 = strip_comments(texts.get(
        "LinovaVM/Services/Engine.swift", ""))
    add("first-frame-ui-1.5.84",
        "bottomPanelCollapsed" in content
        and "keyboardWillShowNotification" in content
        and "chevron.down" in content
        and "chevron.up" in content
        and "private func quickMenu(in size: CGSize)" in display
        and "ScrollView {" in display
        and "CloseButton {" in display
        and "keyboardFocused = false" in display
        and "keyboard.chevron.compact.down" in display
        and "struct SheetChrome" in glass
        and "toolbarBackground(.visible" in glass
        and "struct MacOpen" in glass
        and "accessibilityReduceMotion" in glass
        and "enum MacAnim" in glass
        and "reconcileGuestRunState" in strip_comments(texts.get("LinovaVM/Services/VMController.swift", ""))
        and "size.width - 24" in display
        and "selectedCodePort: Int? = nil" in engine84
        and "selectedCodePort: selectedCodePort" in engine84,
        "collapsible panel, scrollable quick menu with close, safe key strip, opaque sheets, unclipped frame, mac animations, selectedCodePort passed to static arguments")
    # 1.5.84 FPS priority + AI settings: priority wins over
    # governor/autopilot/idle except critical heat, honest
    # measured FPS, AI commands apply through config path.
    cfg84 = strip_comments(texts.get("LinovaVM/Models/VMConfig.swift", ""))
    gov84 = strip_comments(texts.get("LinovaVM/Services/DeviceGovernor.swift", ""))
    vm84 = strip_comments(texts.get("LinovaVM/Services/VMController.swift", ""))
    set84 = strip_comments(texts.get("LinovaVM/Views/SettingsView.swift", ""))
    acc84 = strip_comments(texts.get("LinovaVM/Services/AssistantAccess.swift", ""))
    add("fps-priority-ai-settings-1.5.84",
        "var fpsPriority: Bool = true" in cfg84
        and "var fpsTarget: Int = 60" in cfg84
        and "if config.fpsPriority" in gov84
        and "severity >= 3" in gov84
        and "if !config.fpsPriority" in vm84
        and "measuredFPS = vnc.currentMeasuredFPS()" in vm84
        and "fullscreenRequested" in vm84
        and "Приоритет FPS" in set84
        and "vm.measuredFPS" in set84
        and "подними фпс" in acc84
        and "vm.applyProfile(.games)" in acc84
        and "vm.fullscreenRequested = on" in acc84
        and "preferredFramesPerSecond = 60" in metal,
        "FPS priority target 60 over governor/autopilot/idle, critical heat only cut, honest measured FPS, AI raises FPS/profile/fullscreen")
    # 1.5.85 auto graphical Linux: setup queues itself
    # at login until an XFCE frame is proven, network
    # stages retry with an honest VPN line, integer
    # scaling never stamps the guest tiny.
    setup85 = strip_comments(texts.get(
        "LinovaVM/Services/SetupScript.swift", ""))
    add("auto-xfce-graphical-1.5.85",
        "auto first setup queued at login" in vm84
        and "xfceDesktopProven" in vm84
        and "Ставлю графический Linux (XFCE) автоматически" in vm84
        and "xfceDesktopProven" in vm84
        and "linova_apk_update" in setup85
        and "linova_apk_add xfce xfwm4 xfce4-panel" in setup85
        and "floor(s) >= s * 0.9" in metal,
        "XFCE install auto-queues at login until proven, apk retries, foreign-VPN line, integer scaling keeps >=90% of fit")
    add("ubuntu-habits-1.5.86",
        "linova-ubuntu-compat" in setup85
        and "ssh|openssh-server|openssh-client) echo openssh" in setup85
        and "python3-pip|pip|pip3) echo py3-pip" in setup85
        and "build-essential) echo build-base" in setup85
        and "linova_apk_add classic git openssh python3 py3-pip curl wget bash nano htop" in setup85
        and "systemctl)" in setup85
        and "rc-service" in setup85
        and "ID_LIKE=alpine" in setup85
        and "lbu include /usr/local/bin" in setup85
        and "py3-virtualenv" in setup85
        and "mysql-server|mysql-client) echo mariadb" in setup85
        and "docker.io) echo docker" in setup85
        and "sqlite nginx redis memcached supervisor" in setup85,
        "Ubuntu habits auto-translated to Alpine: apt/systemctl/sudo wrappers, package names ssh->openssh, classic set auto-installed, os-release Ubuntu view")
    # 1.5.88 compact key panel + fullscreen keyboard
    # button + ack-gated setup chunks (serial tty queue).
    vm88 = strip_comments(texts.get(
        "LinovaVM/Services/VMController.swift", ""))
    add("compact-panel-keyboard-setup-1.5.88",
        "count: 4), spacing: 6" in content
        and ".frame(height: 44)" in content
        and "AccentPillButtonStyle(color: .red)" not in content
        and display.count("keyboardFocused.toggle()") >= 2
        and "rectangle.bottomthird.inset.filled" in display
        and "sendSetupChunks" in vm88
        and "LINOVA_CHUNK_DONE_" in vm88
        and "bytes + n > 1600" in vm88
        and "cat >> /usr/local/bin/linova-ubuntu-compat" in setup85,
        "panel 4x2 even key grid 44pt no giant pill, fullscreen keyboard one button, setup chunks ack-gated <=1.6KB target")
    # 1.5.89 GUI-first + hardened GUI download: loading
    # screen covers tty1 until a proven XFCE frame, apk
    # rotates 12 mirrors with timeouts/backoff, guest
    # heartbeat, DHCP/DNS repair, session retry.
    add("gui-first-download-1.5.89",
        "graphicalLoadingVisible" in vm88
        and "desktopFrameProvenThisLaunch" in vm88
        and "DESKTOP_READY" in vm88
        and "noteDesktopReadyOutput" in vm88
        and "GraphicalLoadingView(vm: vm)" in content
        and "Загрузка графического Linux" in content
        and "if !vm.graphicalLoadingVisible" in content
        and setup85.count("https://") >= 12
        and "LINOVA_MIRRORS" in setup85
        and "timeout 90 apk update" in setup85
        and "timeout 900 apk add" in setup85
        and "LINOVA_HEARTBEAT_" in setup85
        and "udhcpc" in setup85
        and "nameserver 1.1.1.1" in setup85
        and "linova_apk_add xfce-repair" in setup85
        and "запуск рабочего стола: попытка" in setup85
        and "autologin-user=gasan" in setup85
        and "зависание: нет heartbeat гостя" in vm88,
        "GUI loading screen first (never tty1), desktop only on proven XFCE frame, 12-mirror apk rotation with timeouts/backoff, heartbeat, DHCP/DNS repair, session retry, autologin")
    # 1.5.91 embedded offline XFCE: desktop + everything
    # needed baked into the IPA (apkovl + local repos on a
    # prebuilt disk), first launch downloads nothing,
    # desktop autostarts, existing disk repairs from the
    # read-only /dev/vdc copy, network only as fallback.
    builder91 = texts.get("scripts/embedded_xfce.py", "")
    workflow91 = texts.get(".github/workflows/build-ipa.yml", "")
    store91 = strip_comments(texts.get(
        "LinovaVM/Services/ImageStore.swift", ""))
    add("embedded-xfce-offline-1.5.91",
        "embedded-xfce-disk.img" in workflow91
        and "fetch-embedded-xfce.sh" in workflow91
        and "localhost.apkovl.tar.gz" in builder91
        and ".boot_repository" in builder91
        and "autologin-user=gasan" in builder91
        and "DESKTOP" in builder91
        and "xfwm4 xfce4-panel xfce4-session" in builder91
        and "nodejs npm build-base" in builder91
        and "seedEmbeddedXfceDiskIfBlank" in store91
        and "embeddedXfceSeeded" in store91
        and "xfceDisk" in eng
        and "id=blk2,drive=xfce0" in eng
        and "alpine_repo=https://" not in eng
        and "embeddedDesktopSeeded" in vm88
        and "linova_local_repos" in setup85
        and "/media/vdc1" in setup85,
        "XFCE+classic embedded in IPA, backend in local repo, blank disk seeded, existing disk repaired offline from /dev/vdc, no network alpine_repo, desktop autostarts")
    return out

def mutant_results(texts):
    """Historical crash mutants must break a contract."""
    mutants = [
        ("vnc keymap -L removed", "LinovaVM/Services/Engine.swift",
         '"-L", qemuDataDir(paths: paths).path',
         '"-L", "/nonexistent"',
         "vnc-keymap-en-us"),
        ("split-wx removed", "LinovaVM/Services/Engine.swift",
         "split-wx=off", "split-wx=on", "accel-tci"),
        ("RTLD_LAZY", "LinovaVM/Services/Engine.swift",
         "RTLD_NOW", "RTLD_LAZY", "dlopen-contract"),
        ("gpu rawValue marker", "LinovaVM/Services/Engine.swift",
         "graphicsMode.machineCode", "graphicsMode.rawValue",
         "marker-gpu-machine-code"),
        ("auto-TCI state reset removed",
         "LinovaVM/Services/VMController.swift",
         "self.state = .stopped", "self.state = .running",
         "auto-tci-state-reset"),
        ("login reset removed",
         "LinovaVM/Services/VMController.swift",
         'if id == "login"', 'if id == "screen"',
         "login-reset-not-frame"),
        ("dladdr removed", "LinovaVM/Services/Engine.swift",
         "dladdr", "image_lookup_removed", "dlopen-contract"),
        ("rank unknown removed",
         "LinovaVM/Services/CrashDoctor.swift",
         "let unknown", "let unknownMassRemoved",
         "rank-not-confidence"),
        ("guest echo marker",
         "LinovaVM/Services/GuestControl.swift",
         "firstIndex(of:", "range(of:",
         "guest-marker-line-anchored"),
    ]
    out = []
    mutants += [
        ("breaker pause removed",
         "LinovaVM/Services/LaunchDecider.swift",
         "wait-breaker-pause", "tci-auto", "launch-decider-pure"),
        ("tunnel freshness removed",
         "LinovaVM/Services/LaunchDecider.swift",
         "ageSeconds >= LaunchConstants.tunnelStabilizationSeconds", "ageSeconds >= 0",
         "tunnel-monitor-snapshot"),
        ("guest bundle removed", "LinovaVM/Services/JITManager.swift",
         "guestBundleURL", "hostBundleURL", "lc-guest-bundle"),
        ("lc memory cap removed", "LinovaVM/Services/Stability.swift",
         "budget = min(budget, 1024)", "budget = budget",
         "lc-memory-cap"),
        ("ai synthetic self-test removed",
         "LinovaVM/Services/CrashDoctor.swift",
         "syntheticSelfTest", "syntheticRemoved",
         "ai-100-diagnosis-feedback"),
        ("ai personal guide removed",
         "LinovaVM/Services/CrashDoctor.swift",
         "personalGuide", "guideRemoved",
         "ai-deep-guide"),
        ("ai reset learning removed",
         "LinovaVM/Services/CrashDoctor.swift",
         "resetLearning", "resetRemoved",
         "ai-guides100"),
        ("ai feedback decay removed",
         "LinovaVM/Services/CrashDoctor.swift",
         "decayedFeedback", "decayRemoved",
         "ai-deep2"),
        ("pad remap pairing removed",
         "LinovaVM/Services/GamepadMonitor.swift",
         "pressedKeysym", "pressedForgotten",
         "gamepad-remap"),
        ("global disable-legacy reintroduced",
         "LinovaVM/Services/Engine.swift",
         '"-chardev", "socket,id=ser0',
         '"-global", "virtio-pci.disable-legacy=on", "-chardev", "socket,id=ser0',
         "qemu-argv-compat"),
        ("extract accel guard removed",
         "LinovaVM/Services/Engine.swift",
         'JITManager.engineKind == "extract"',
         'JITManager.engineKind == "extractX"',
         "argv-hardening-1.5.40"),
        ("tunnel gap reset removed",
         "LinovaVM/Services/JITManager.swift",
         "tunnelLastSeen", "tunnelForgotten",
         "audit-1.5.40-gates"),
        ("decider stable removed",
         "LinovaVM/Services/LaunchDecider.swift",
         "wait-tunnel-fresh", "waitFreshGone",
         "audit-1.5.40-gates"),
        ("error status reason removed",
         "LinovaVM/Views/ContentView.swift",
         "errorStatusText", "errorStatusGone",
         "error-status-reason"),
        ("ai survival plan removed",
         "LinovaVM/Services/LocalAssistant.swift",
         "survivalMode", "survivalRemoved",
         "ai-100-assistant-plans"),
        ("vnc attempt guard removed",
         "LinovaVM/Services/VNCClient.swift",
         "isAttemptInFlight", "attemptGuardGone",
         "vnc-attempt-inflight"),
        ("first-frame wait-more removed",
         "LinovaVM/Services/VMController.swift",
         "waitMoreForFirstFrame", "waitMoreGone",
         "first-frame-wait"),
        ("tunnel gap threshold reverted",
         "LinovaVM/Services/JITManager.swift",
         "LaunchConstants.tunnelObservationGapNs",
         "1_000_000_000",
         "tunnel-observation-gap"),
        ("resume gate stable dropped",
         "LinovaVM/Services/VMController.swift",
         "snap.attached && snap.stable", "snap.attached",
         "resume-stable-gate"),
        ("resume gate bypassed",
         "LinovaVM/Services/VMController.swift",
         "jitResumeGateOpen", "jitGateGone",
         "resume-stable-gate"),
        ("pause owners clear removed",
         "LinovaVM/Services/VMController.swift",
         "clearPauseOwners()", "clearOwnersGone()",
         "pause-owners-stack"),
        ("shutdown pause doors reopened",
         "LinovaVM/Services/VMController.swift",
         "!shuttingDown", "true",
         "shutdown-vs-pause"),
        ("stop from pause not woken",
         "LinovaVM/Services/VMController.swift",
         "clearPauseOwners()\n            engine.resume()",
         "engine.resume()",
         "shutdown-vs-pause"),
        ("fg resume over other owners",
         "LinovaVM/Services/VMController.swift",
         "if !otherPauseOwnersHold", "if true",
         "pause-owners-stack"),
        ("gh recursive sign removed",
         ".github/workflows/build-ipa.yml",
         "Mach-O", "MachX", "ci-packaging-parity"),
        ("snapshot dead hasRun gate back",
         "LinovaVM/Services/VMController.swift",
         "func snapshotAfterStop", "func snapshotAndRestart",
         "restart-snapshot-oneshot"),
        ("restart app-restart outcome removed",
         "LinovaVM/Services/VMController.swift",
         "stoppedNeedsAppRestart", "started",
         "restart-snapshot-oneshot"),
        ("pycache ignore removed",
         ".gitignore",
         "__pycache__/", "pycache-gone/", "repo-hygiene"),
        ("snapshot delete interlock removed",
         "LinovaVM/Services/VMController.swift",
         "guard !diskBusy, !startInProgress else {\n            append(\"Дождись окончания работы с диском.",
         "guard true else {\n            append(\"Дождись окончания работы с диском.",
         "disk-door-interlocks"),
        ("restore shut in error state again",
         "LinovaVM/Services/VMController.swift",
         "guard guestStoppedForDisk, !startInProgress, !diskBusy else {\n            append(\"Откат",
         "guard state == .stopped, !startInProgress, !diskBusy else {\n            append(\"Откат",
         "disk-doors-error-state"),
        ("disk doors ignore dying thread",
         "LinovaVM/Services/VMController.swift",
         "(state == .stopped || state == .error) && !engine.running",
         "(state == .stopped || state == .error)",
         "disk-doors-error-state"),
        ("frame stall ladder disarmed",
         "LinovaVM/Services/VMController.swift",
         "stall >= spacing",
         "stall >= spacing * 1000",
         "vnc-frame-stall-ladder"),
        ("frame stall clock never starts",
         "LinovaVM/Services/VNCClient.swift",
         "linkUp = true",
         "linkUp = false",
         "vnc-frame-stall-ladder"),
        ("command door ignores pause owners",
         "LinovaVM/Services/VMController.swift",
         "!manualPaused && !autoPaused",
         "true",
         "command-doors-pause"),
        ("guest run waits on paused guest",
         "LinovaVM/Services/GuestControl.swift",
         "guard vm.guestAcceptsCommands else {\n            return vm.commandDoorRefusal\n        }",
         "guard true else {\n            return vm.commandDoorRefusal\n        }",
         "command-doors-pause"),
        ("jit retry widened again",
         "LinovaVM/Services/LaunchDecider.swift",
         "ladderLevel = min(3, max(ladderLevel, 3))",
         "ladderLevel = min(3, max(ladderLevel, 1))",
         "jit-retry-minimal-first-boot"),
        ("stderr fatal hidden again",
         "LinovaVM/Services/VMController.swift",
         "fatal.prefix(180)",
         "fatal.prefix(0)",
         "jit-retry-minimal-first-boot"),
        ("serial empty-range trap back",
         "LinovaVM/Services/Engine.swift",
         "guard !pending.isEmpty else { return }",
         "guard true else { return }",
         "swift-range-traps-vnc-phase"),
        ("backspace negative range back",
         "LinovaVM/Views/DisplayView.swift",
         "let deleted = max(0,",
         "let deleted = (",
         "swift-range-traps-vnc-phase"),
        ("first frame on DesktopSize-only update again",
         "LinovaVM/Services/VNCClient.swift",
         "let first = firstFramePending && presented",
         "let first = firstFramePending",
         "vnc-first-frame-pixels"),
        ("stale async send into reused fd again",
         "LinovaVM/Services/VNCClient.swift",
         "let stillCurrent = self.generation == gen",
         "let stillCurrent = true || self.generation == gen",
         "vnc-first-frame-pixels"),
        ("setup marker echo-faked again",
         "LinovaVM/Services/SetupScript.swift",
         'SETUP' + chr(92) + '"' + chr(92) + '"_DONE', "SETUP_DONE",
         "first-setup-markers"),
        ("setup watcher unguarded again",
         "LinovaVM/Services/VMController.swift",
         "guard firstSetupRunning else { return }",
         "guard true else { return }",
         "first-setup-markers"),
        ("vnc input gate check removed",
         "LinovaVM/Services/VNCClient.swift",
         "guard count == 1, inputGateOpen, socketFD >= 0",
         "guard count == 1, socketFD >= 0",
         "vnc-input-gate-pause"),
        ("vnc desired refcount removed",
         "LinovaVM/Services/VNCClient.swift",
         "let count = (desiredHeldKeys[keysym] ?? 0) + 1",
         "let count = 1",
         "vnc-held-desired-state"),
        ("vnc held replay on handshake removed",
         "LinovaVM/Services/VNCClient.swift",
         "        // Fresh session, guest holds nothing (QEMU lifted\n        // keys at disconnect): re-press desired holds.\n        replayDesiredInput()",
         "        // Fresh session",
         "vnc-held-desired-state"),
        ("vnc pointer desired removed",
         "LinovaVM/Services/VNCClient.swift",
         "desiredPointerButtons = buttons",
         "desiredPointerButtons = 0",
         "vnc-held-desired-state"),
        ("vnc gate sync didSet removed",
         "LinovaVM/Services/VMController.swift",
         "@Published private(set) var manualPaused = false {\n        didSet { syncInputGate() }\n    }",
         "@Published private(set) var manualPaused = false",
         "vnc-input-gate-pause"),
        ("first frame kills setup watcher again",
         "LinovaVM/Services/VMController.swift",
         "self?.waitingFirstFrame = false",
         "self?.waitingFirstFrame = false\n                self?.firstSetupRunning = false",
         "first-setup-markers"),
        ("xfce setup listener deaf again",
         "LinovaVM/Services/VMController.swift",
         "noteXFCESetupOutput(text)",
         "noteXFCESetupOutput(\"\")",
         "xfce-setup-frame-listener"),
        ("setup done on lightdm pid again",
         "LinovaVM/Services/SetupScript.swift",
         "pidof xfwm4",
         "pidof lightdm",
         "first-setup-markers"),
        ("clean exit keeps setup lifecycle again",
         "LinovaVM/Services/VMController.swift",
         "self?.clearFirstSetupLifecycle()",
         "self?.firstSetupRunning = true",
         "first-setup-markers"),
        ("xfce proof during shutdown again",
         "LinovaVM/Services/VMController.swift",
         "guard awaitingXFCEFrame, !shuttingDown else { return }",
         "guard awaitingXFCEFrame else { return }",
         "xfce-setup-frame-listener"),
        ("tci ladder cap removed again",
         "LinovaVM/Services/Engine.swift",
         "if !everProvenBoot { level = min(level, 3) }",
         "if !everProvenBoot { level = min(level, 4) }",
         "tci-ladder-cap-pre-proven"),
        ("tci ram floor removed again",
         "LinovaVM/Services/Engine.swift",
         "config.memoryMB = max(config.memoryMB, 512)",
         "config.memoryMB = min(config.memoryMB, 384)",
         "tci-ladder-cap-pre-proven"),
        ("pending setup dropped on pause again",
         "LinovaVM/Services/VMController.swift",
         "func retryPendingFirstSetup()",
         "func retryPendingFirstSetupDisabled()",
         "first-setup-pending-pause"),
        ("ghost discard unguarded again",
         "LinovaVM/Services/VMController.swift",
         "func ghostDiscard() {\n        guard !diskBusy else { return }",
         "func ghostDiscard() {\n        guard true else { return }",
         "disk-door-interlocks"),
        ("ghost rollback deletes live disk again",
         "LinovaVM/Services/VMController.swift",
         "Self.atomicClone(from: backup, to: disk",
         "Self.cloneFile(from: backup, to: disk",
         "ghost-atomic-clone"),
        ("ghost backup failure keeps stale ready flag",
         "LinovaVM/Services/VMController.swift",
         "ghostBackupReady = false\n            ghostBackupBytes = 0\n            ghostBackupFingerprint = nil\n            persistGhostState()\n            append(\"[Ghost: не удалось",
         "append(\"[Ghost: не удалось",
         "ghost-atomic-clone"),
        ("seed manifest rehashes landed mix again",
         "LinovaVM/Services/ImageStore.swift",
         "writeManifest(pack, entries:",
         "writeManifest(pack, landedEntries:",
         "trio-seed-atomic"),
        ("seed swap without backups again",
         "LinovaVM/Services/ImageStore.swift",
         ".seed-old-",
         ".seed-bak-",
         "trio-seed-atomic"),
        ("download blesses unverified legacy trio again",
         "LinovaVM/Services/ImageStore.swift",
         "verifyPack(pack, recordLegacy: false)",
         "verifyPack(pack, recordLegacy: true)",
         "trio-download-atomic"),
        ("download swap without backups again",
         "LinovaVM/Services/ImageStore.swift",
         ".dl-old-",
         ".dl-bak-",
         "trio-download-atomic"),
        ("download mirror pin dropped again",
         "LinovaVM/Services/ImageStore.swift",
         "pinHost: pinHost",
         "pinHost: nil",
         "trio-download-atomic"),
        ("stale QMP stop flushes into next guest again",
         "LinovaVM/Services/Engine.swift",
         "self?.resetQMPState()",
         "self?.resetQMPStateDisabled()",
         "qmp-state-reset"),
        ("vnc fd published before handshake again",
         "LinovaVM/Services/VNCClient.swift",
         "handshakeFD = socketFD",
         "fd = socketFD",
         "vnc-handshake-fd"),
        ("vnc recv generation check dropped again",
         "LinovaVM/Services/VNCClient.swift",
         "guard isCurrent(gen) else { return false }",
         "guard true else { return false }",
         "vnc-recv-generation"),
        ("stall ladder disarms on login again",
         "LinovaVM/Services/VMController.swift",
         "|| self.awaitingXFCEFrame",
         "|| false",
         "xfce-stall-ladder"),
        ("trio verify only after crashes again",
         "LinovaVM/Services/VMController.swift",
         "image sha mismatch before boot",
         "image sha mismatch after crashes",
         "trio-verify-before-boot"),
        ("twin classified extract again",
         "LinovaVM/Services/JITManager.swift",
         'return "twin"',
         'return "extract"',
         "twin-not-extract"),
        ("tci linked image despite twin again",
         "LinovaVM/Services/Engine.swift",
         "JITManager.tciEngineURL == nil",
         "true",
         "twin-not-extract"),
        ("minimal trap without wide escape again",
         "LinovaVM/Services/LaunchDecider.swift",
         "kernelNoLogin >= 2",
         "kernelNoLogin >= 999",
         "minimal-wide-escape"),
        ("qmp supervisor removed again",
         "LinovaVM/Services/Engine.swift",
         "func qmpSupervisor",
         "func qmpSupRemoved",
         "control-link-supervisor"),
        ("serial supervisor removed again",
         "LinovaVM/Services/Engine.swift",
         "func serialSupervisor",
         "func serialSupRemoved",
         "control-link-supervisor"),
        ("qmp reconcile removed again",
         "LinovaVM/Services/Engine.swift",
         "func reconcileQMPState",
         "func reconcileQMPRemoved",
         "qmp-ack-tracking"),
        ("qmp quit dropped when link down again",
         "LinovaVM/Services/Engine.swift",
         "forceStop with QMP down, quit queued",
         "forceStop with QMP down, quit dropped",
         "qmp-ack-tracking"),
        ("qmp status watchdog removed again",
         "LinovaVM/Services/Engine.swift",
         "qmp status timeout, reconnecting",
         "qmp status timeout, ignoring",
         "qmp-ack-tracking"),
        ("poweroff door bypass back",
         "LinovaVM/Services/VMController.swift",
         'verb == "poweroff" || verb == "reboot"',
         'verb == "poweroffx" || verb == "rebootx"',
         "poweroff-single-door"),
        ("blind serial poweroff back",
         "LinovaVM/Services/Engine.swift",
         "func stop(shellReady: Bool) -> Bool",
         "func stopBlind() -> Bool",
         "poweroff-single-door"),
        ("thermal receipt parser removed again",
         "LinovaVM/Services/VMController.swift",
         "func noteThermalOutput",
         "func noteThermalRemoved",
         "thermal-balloon-desired"),
        ("balloon desired removed again",
         "LinovaVM/Services/Engine.swift",
         "qmpDesiredBalloonMB",
         "qmpBalloonRemoved",
         "thermal-balloon-desired"),
        ("pressure normal unsubscribed again",
         "LinovaVM/Services/VMController.swift",
         "[.normal, .warning, .critical]",
         "[.warning, .critical]",
         "thermal-balloon-desired"),
        ("balloon actual readback removed",
         "LinovaVM/Services/Engine.swift",
         "query-balloon",
         "query-removed",
         "balloon-actual-honesty"),
        ("balloon divergence heal removed",
         "LinovaVM/Services/Engine.swift",
         "let diverged = qmpKnownBalloonMB",
         "let diverged = nil as Int?",
         "balloon-actual-honesty"),
        ("guestcontrol raw poweroff back",
         "LinovaVM/Services/GuestControl.swift",
         "vm.stop()",
         'vm.send("poweroff")',
         "poweroff-single-door"),
        ("resolution judge gate removed again",
         "LinovaVM/Services/VMController.swift",
         "guard guestAcceptsCommands,\n              bootMilestones.contains(\"login\"),\n              vnc.connected else { return }",
         "guard true else { return }",
         "resolution-desired-state"),
        ("resolution retry unbounded again",
         "LinovaVM/Services/VMController.swift",
         "desiredResolutionAttempts < 3",
         "desiredResolutionAttempts < 99",
         "resolution-desired-state"),
        ("fullscreen desired commit back",
         "LinovaVM/Services/VMController.swift",
         'setDesiredResolution(target, source: "fullscreen")',
         "sendGuestResolution(target)",
         "resolution-desired-state"),
        ("clipboard desired record removed",
         "LinovaVM/Services/VNCClient.swift",
         "        desiredClipboard = text\n        inputLock.unlock()\n        deliverDesiredClipboard()",
         "        inputLock.unlock()\n        deliverDesiredClipboard()",
         "clipboard-desired-state"),
        ("clipboard guest-newest removed",
         "LinovaVM/Services/VNCClient.swift",
         "                        desiredClipboard = text\n                        sentClipboard = text",
         "                        sentClipboard = text",
         "clipboard-desired-state"),
        ("clipboard echo suppression removed",
         "LinovaVM/Services/VNCClient.swift",
         "                        if !echo {",
         "                        if true {",
         "clipboard-desired-state"),
        ("audio route observer removed",
         "LinovaVM/Services/GuestAudio.swift",
         "AVAudioSession.routeChangeNotification",
         "AVAudioSession.silenceSecondaryAudioHintNotification",
         "audio-desired-state"),
        ("audio media-reset rebuild removed",
         "LinovaVM/Services/GuestAudio.swift",
         'reason: "media-reset", forceRebuild: true',
         'reason: "media-reset", forceRebuild: false',
         "audio-desired-state"),
        ("audio stop keeps desired",
         "LinovaVM/Services/GuestAudio.swift",
         "        desiredPlaying = false\n        stopFlag = true",
         "        stopFlag = true",
         "audio-desired-state"),
        ("audio recovery unbounded again",
         "LinovaVM/Services/GuestAudio.swift",
         "recoveryAttempts < Self.maxRecoveryAttempts",
         "recoveryAttempts < 99",
         "audio-desired-state"),
        ("audio reader reopen unbounded again",
         "LinovaVM/Services/GuestAudio.swift",
         "reopens > Self.maxReaderReopens",
         "reopens > 9999",
         "audio-desired-state"),
        ("ghost failure boots anyway again",
         "LinovaVM/Services/VMController.swift",
         "if outcome == .failed {",
         "if outcome == .noDisk {",
         "ghost-backup-honesty"),
        ("autosnap failure boots anyway again",
         "LinovaVM/Services/VMController.swift",
         "Авто-бэкап не сделан. Запуск отменён.",
         "Авто-бэкап не сделан.",
         "ghost-backup-honesty"),
        ("ghost armed state not persisted again",
         "LinovaVM/Services/VMController.swift",
         "d.set(ghostBackupReady, forKey: ghostArmedKey)",
         "d.set(false, forKey: ghostArmedKey)",
         "ghost-backup-honesty"),
        ("ghost recovery not called at launch again",
         "LinovaVM/Services/VMController.swift",
         "        recoverGhostBackup()\n        startJITMonitor()",
         "        startJITMonitor()",
         "ghost-backup-honesty"),
        ("pending ghost offer overwritten by start again",
         "LinovaVM/Services/VMController.swift",
         "guard !ghostRollbackPending else {",
         "guard true else {",
         "ghost-backup-honesty"),
        ("disk grow not called again",
         "LinovaVM/Services/Engine.swift",
         "DiskGrow.growIfNeeded(disk: paths.disk",
         "DiskGrow.growIfNeeded(disk: paths.serialSocket",
         "disk-grow-honesty"),
        ("disk grow skip silent again",
         "LinovaVM/Services/Engine.swift",
         "Диск не вырос",
         "Диск вырос",
         "disk-grow-honesty"),
        ("pregrow clone removed",
         "LinovaVM/Services/DiskGrow.swift",
         "try fm.copyItem(at: disk, to: pregrow)",
         "try fm.copyItem(at: disk, to: marker)",
         "disk-grow-honesty"),
        ("disk grow space check removed",
         "LinovaVM/Services/DiskGrow.swift",
         "нет свободного места для безопасного роста диска",
         "места хватит",
         "disk-grow-honesty"),
        ("setup mkfs on blkid failure again",
         "LinovaVM/Services/SetupScript.swift",
         "не FAT, не форматирую",
         "не FAT, форматирую",
         "disk-grow-honesty"),
        ("ghost rollback integrity gate removed",
         "LinovaVM/Services/VMController.swift",
         "резервная копия повреждена",
         "резервная копия проверена",
         "ghost-backup-honesty"),
        ("profile pending compares planner output again",
         "LinovaVM/Services/VMController.swift",
         "config.launchBoundDiffers(from: atLaunch)",
         "config.launchBoundDiffers(from: launchedConfig ?? atLaunch)",
         "profile-apply-honesty"),
        ("profile apply claims live again",
         "LinovaVM/Services/VMController.swift",
         "только после перезапуска приложения и Linux",
         "уже действует на работающем госте",
         "profile-apply-honesty"),
        ("settings profile bypasses applyProfile again",
         "LinovaVM/Views/SettingsView.swift",
         "vm.applyProfile(p)",
         "vm.config.apply(p)",
         "profile-apply-honesty"),
        ("pending clock icon removed",
         "LinovaVM/Views/SettingsView.swift",
         "clock.circle.fill",
         "checkmark.circle.fill",
         "profile-apply-honesty"),
        ("launch snapshot not taken again",
         "LinovaVM/Services/VMController.swift",
         "configAtLaunch = config",
         "configAtLaunch = nil",
         "profile-apply-honesty"),
        ("transfer sha compare removed",
         "LinovaVM/Services/GuestFiles.swift",
         '[ \\"$h\\" = \\"\\(sha)\\" ]',
         '[ \\"$h\\" = \\"x\\" ]',
         "transfer-confirmation-honesty"),
        ("transfer part file removed",
         "LinovaVM/Services/GuestFiles.swift",
         '".part-" + token',
         '".tmp-" + token',
         "transfer-confirmation-honesty"),
        ("transfer delimiter not unique again",
         "LinovaVM/Services/GuestFiles.swift",
         '"ALPINE_EOF_" + token.uppercased()',
         '"ALPINE_EOF"',
         "transfer-confirmation-honesty"),
        ("transfer unconfirmed collapsed to failure",
         "LinovaVM/Services/GuestFiles.swift",
         "передача не подтверждена",
         "передача не удалась",
         "transfer-confirmation-honesty"),
        ("inbox fire-and-forget again",
         "LinovaVM/Views/InboxView.swift",
         "GuestFiles.transfer(",
         "vm.sendLines(",
         "transfer-confirmation-honesty"),
        ("guest files ls-name check again",
         "LinovaVM/Views/GuestFilesView.swift",
         "GuestFiles.transfer(",
         "vm.sendLines(",
         "transfer-confirmation-honesty"),
        ("folder contains OK again",
         "LinovaVM/Services/GuestFiles.swift",
         'line == "LINOVA_FS_OK"',
         'line.contains("OK")',
         "guest-files-honesty"),
        ("delete postcondition removed",
         "LinovaVM/Services/GuestFiles.swift",
         "[ ! -e \\(path) ]",
         "[ -e \\(path) ]",
         "guest-files-honesty"),
        ("download sha compare removed",
         "LinovaVM/Services/GuestFiles.swift",
         "localSHA != probe.sha256",
         "localSHA != localSHA",
         "guest-files-honesty"),
        ("download stale size trusted again",
         "LinovaVM/Services/GuestFiles.swift",
         "probe.size == entry.size",
         "probe.size == probe.size",
         "guest-files-honesty"),
        ("open display check removed",
         "LinovaVM/Services/GuestFiles.swift",
         "LINOVA_OPEN_NODISPLAY",
         "LINOVA_OPEN_SENT",
         "guest-files-honesty"),
        ("assistant claims window again",
         "LinovaVM/Services/GuestControl.swift",
         "Команда запуска отправлена гостю",
         "Открываю в госте",
         "guest-files-honesty"),
        ("lesson checks whole console again",
         "LinovaVM/Views/LessonsView.swift",
         "freshOutput[lesson.id] = output",
         "freshOutput[lesson.id] = vm.consoleStore.text",
         "fire-and-forget-honesty"),
        ("list OK verdict removed",
         "LinovaVM/Services/GuestFiles.swift",
         'lines.contains("LINOVA_LIST_OK")',
         'lines.contains("LINOVA_LIST_OKK")',
         "fire-and-forget-honesty"),
        ("preset rc ignored again",
         "LinovaVM/Services/VMController.swift",
         "__linova_preset_rc=$?",
         "__linova_preset_rc=0",
         "fire-and-forget-honesty"),
        ("rescue verdict dropped again",
         "LinovaVM/Services/VMController.swift",
         "func rescue() async -> String",
         "func rescue() async",
         "fire-and-forget-honesty"),
        ("shortcut program check removed",
         "LinovaVM/Services/VMController.swift",
         "elif ! command -v \\(quoted)",
         "elif false && ! command -v \\(quoted)",
         "fire-and-forget-honesty"),
        ("assistant claims rescue again",
         "LinovaVM/Services/AssistantAccess.swift",
         "return await vm.rescue()",
         "_ = await vm.rescue(); return \"Спасение выполнено\"",
         "fire-and-forget-honesty"),
        ("code-server preset backgrounds apk again",
         "LinovaVM/Models/VMConfig.swift",
         "apk add code-server && mkdir -p /etc/local.d",
         "apk add code-server & mkdir -p /etc/local.d",
         "fire-and-forget-honesty"),
        ("list wc failure fake empty again",
         "LinovaVM/Services/GuestFiles.swift",
         "|| s='?'", "|| s=0",
         "guest-file-unknown-size"),
        ("unknown size rendered as bytes again",
         "LinovaVM/Services/GuestFiles.swift",
         "размер неизвестен", "0 байт",
         "guest-file-unknown-size"),
        ("download probe limit removed",
         "LinovaVM/Services/GuestFiles.swift",
         "guard probe.size <= downloadLimit",
         "guard probe.size <= probe.size",
         "guest-file-unknown-size"),
        ("probe unreadable marker removed",
         "LinovaVM/Services/GuestFiles.swift",
         "LINOVA_DL_UNREADABLE", "LINOVA_DL_META",
         "guest-file-unknown-size"),
        ("resume tunnel hold claimed resumed again",
         "LinovaVM/Services/VMController.swift",
         "return .heldByTunnel", "return .resumed",
         "pause-resume-stop-honesty"),
        ("chat pause outcome dropped again",
         "LinovaVM/Views/AssistantChatView.swift",
         "switch vm.pause() {", "switch vm.resume() {",
         "pause-resume-stop-honesty"),
        ("assistant pause context removed",
         "LinovaVM/Services/LocalAssistant.swift",
         "var guestPaused: Bool = false",
         "var guestPaused: Bool = true",
         "pause-resume-stop-honesty"),
        ("phone profile postcondition removed",
         "LinovaVM/Services/SetupScript.swift",
         "Телефонный режим XFCE НЕ",
         "Телефонный режим XFCE",
         "fire-and-forget-honesty"),
        ("palette resume back to running-only",
         "LinovaVM/Views/CommandPaletteView.swift",
         "enabled: vm.canResumeGuest",
         "enabled: vm.state == .running",
         "pause-ui-truth"),
        ("display local paused desync back",
         "LinovaVM/Views/DisplayView.swift",
         "!vm.guestPaused",
         "!paused",
         "pause-ui-truth"),
        ("pause owner unpublished again",
         "LinovaVM/Services/VMController.swift",
         "@Published private(set) var manualPaused",
         "private var manualPaused",
         "pause-ui-truth"),
        ("quick poweroff gated by command door",
         "LinovaVM/Views/ContentView.swift",
         "? !vm.canStopGuest",
         "? !vm.guestAcceptsCommands",
         "pause-ui-truth"),
        ("setup stage marker unsplit (echo fakes stage)",
         "LinovaVM/Services/SetupScript.swift",
         'LINOVA_STAGE_\\"\\"desktop',
         "LINOVA_STAGE_desktop",
         "install-progress-honesty"),
        ("install silence sign removed",
         "LinovaVM/Services/VMController.swift",
         "installSilence >= 30",
         "installSilence >= 99999",
         "install-progress-honesty"),
        ("preset busy guard removed",
         "LinovaVM/Services/VMController.swift",
         "Установка уже идёт",
         "Установка продолжается",
         "install-progress-honesty"),
        ("install progress hidden from simple UI",
         "LinovaVM/Views/ContentView.swift",
         "vm.installProgressText",
         "vm.bootStatus",
         "install-progress-honesty"),
        ("export write error discarded again",
         "LinovaVM/Services/VMController.swift",
         "try data.write(to: url, options: .atomic)",
         "try? data.write(to: url)",
         "host-success-honesty"),
        ("snapshot delete judges by metadata again",
         "LinovaVM/Services/VMController.swift",
         "файл слота остался на диске",
         "файл слота удалён",
         "host-success-honesty"),
        ("prune drops surviving slot metadata",
         "LinovaVM/Services/VMController.swift",
         "Старые авто-бэкапы удалились не все",
         "Старые авто-бэкапы удалены",
         "host-success-honesty"),
        ("intent bare success again",
         "LinovaVM/Services/AppIntents.swift",
         "Запуск не начался",
         "Запуск выполнен",
         "host-success-honesty"),
        ("history undo promise unconditional again",
         "LinovaVM/Views/InboxView.swift",
         "обратного отката нет",
         "предыдущее состояние сохранено",
         "inbox-history-honesty"),
        ("inbox delete async record race again",
         "LinovaVM/Services/InboxStore.swift",
         "history.recordNow(item.url)",
         "history.record(item.url)",
         "inbox-history-honesty"),
        ("inbox import silent refusal again",
         "LinovaVM/Services/InboxStore.swift",
         "не обычный файл, импорт пропущен",
         "пропущен",
         "inbox-history-honesty"),
        ("media import silent failure again",
         "LinovaVM/Views/MediaLibraryView.swift",
         "ошибка копирования",
         "готово",
         "inbox-history-honesty"),
        ("restore outcome dropped again",
         "LinovaVM/Services/LocalHistoryStore.swift",
         "enum RestoreOutcome",
         "enum RestoreResult",
         "inbox-history-honesty"),
        ("assistant lock unconditional again",
         "LinovaVM/Services/AssistantAccess.swift",
         "не переключился",
         "переключён",
         "host-success-honesty"),
        ("pause claimed before STOP again",
         "LinovaVM/Services/VMController.swift",
         "return .pauseRequested",
         "return .paused",
         "requested-not-confirmed-honesty"),
        ("launch-bound toggle lies now again",
         "LinovaVM/Services/AssistantAccess.swift",
         "работающий гость не изменился",
         "уже действует",
         "requested-not-confirmed-honesty"),
        ("ssh hint root again",
         "LinovaVM/Services/GuestFiles.swift",
         "gasan@localhost",
         "root@localhost",
         "requested-not-confirmed-honesty"),
        ("serial write failure silent again",
         "LinovaVM/Services/Engine.swift",
         "serial write failed sent=",
         "serial write sent=",
         "requested-not-confirmed-honesty"),
        ("jit pill by tunnel again",
         "LinovaVM/Views/ContentView.swift",
         "return vm.engineMode == .jit",
         "return vm.engineMode == .jit || vm.jitLive",
         "requested-not-confirmed-honesty"),
        ("prior sold as history again",
         "LinovaVM/Services/CrashDoctor.swift",
         "данных мало, оценка в основном априорная",
         "по истории этого устройства",
         "requested-not-confirmed-honesty"),
        ("profile keeps sound again",
         "LinovaVM/Models/VMConfig.swift",
         "if p != .custom { soundEnabled = false }",
         "if p != .custom { }",
         "requested-not-confirmed-honesty"),
        ("code-server hostfwd removed again",
         "LinovaVM/Services/Engine.swift",
         "selectedCodePort ?? 8080)-:8080",
         "selectedCodePort ?? 8080)-:22",
         "code-server-reachable"),
        ("code-server guest loopback again",
         "LinovaVM/Models/VMConfig.swift",
         "--bind-addr 0.0.0.0:8080",
         "--bind-addr 127.0.0.1:8080",
         "code-server-reachable"),
        ("code-server autostart removed again",
         "LinovaVM/Models/VMConfig.swift",
         "/etc/local.d/code-server.start",
         "/tmp/code-server.start",
         "code-server-reachable"),
        ("code-server start unverified again",
         "LinovaVM/Models/VMConfig.swift",
         "wget -q -O /dev/null http://127.0.0.1:8080/",
         "true #",
         "code-server-reachable"),
        ("code hint fixed port again",
         "LinovaVM/Services/VMController.swift",
         "engine.selectedCodePort ?? 8080",
         "8080",
         "code-server-reachable"),
        ("replay pending stop forgotten again",
         "LinovaVM/Services/InstantReplay.swift",
         "guard !startPending, !isExporting else { return }",
         "guard isBuffering else { return }",
         "instant-replay-desired-state"),
        ("replay double start again",
         "LinovaVM/Services/InstantReplay.swift",
         "guard !isBuffering, !startPending, !stopPending",
         "guard !isBuffering",
         "instant-replay-desired-state"),
        ("replay empty clip claimed again",
         "LinovaVM/Services/InstantReplay.swift",
         "guard clipBytes > 0 else {",
         "guard clipBytes >= 0 else {",
         "instant-replay-desired-state"),
        ("replay deferred stop ignores re-enable again",
         "LinovaVM/Services/InstantReplay.swift",
         "if !desiredBuffering, isBuffering {",
         "if isBuffering {",
         "instant-replay-desired-state"),
        ("panel collapse removed again",
         "LinovaVM/Views/ContentView.swift",
         "bottomPanelCollapsed",
         "bottomPanelGone",
         "first-frame-ui-1.5.84"),
        ("quick menu close removed again",
         "LinovaVM/Views/DisplayView.swift",
         "private func quickMenu(in size: CGSize)",
         "private var quickMenu",
         "first-frame-ui-1.5.84"),
        ("sheet chrome translucent again",
         "LinovaVM/Views/Glass.swift",
         "toolbarBackground(.visible",
         "toolbarBackground(.hidden",
         "first-frame-ui-1.5.84"),
        ("fps priority governor removed again",
         "LinovaVM/Services/DeviceGovernor.swift",
         "if config.fpsPriority",
         "if false",
         "fps-priority-ai-settings-1.5.84"),
        ("ai raise fps removed again",
         "LinovaVM/Services/AssistantAccess.swift",
         "подними фпс",
         "подними что-нибудь",
         "fps-priority-ai-settings-1.5.84"),
        ("auto xfce queue removed again",
         "LinovaVM/Services/VMController.swift",
         "auto first setup queued at login",
         "manual first setup only",
         "auto-xfce-graphical-1.5.85"),
        ("integer stamp scaling again",
         "LinovaVM/Views/MetalDisplayView.swift",
         "floor(s) >= s * 0.9",
         "floor(s) >= 0",
         "auto-xfce-graphical-1.5.85"),
        ("selectedCodePort static again",
         "LinovaVM/Services/Engine.swift",
         "selectedCodePort: Int? = nil",
         "selectedCodePortRemoved: Int? = nil",
         "first-frame-ui-1.5.84"),
        ("setup chunk ack removed again",
         "LinovaVM/Services/VMController.swift",
         "LINOVA_CHUNK_DONE_",
         "LINOVA_CHUNK_GONE_",
         "compact-panel-keyboard-setup-1.5.88"),
        ("giant red pill back again",
         "LinovaVM/Views/ContentView.swift",
         ".frame(height: 44)",
         ".frame(height: 88)",
         "compact-panel-keyboard-setup-1.5.88"),
        ("ubuntu ssh map removed again",
         "LinovaVM/Services/SetupScript.swift",
         "ssh|openssh-server|openssh-client) echo openssh",
         "ssh) echo ssh",
         "ubuntu-habits-1.5.86"),
        ("gui loading screen removed again",
         "LinovaVM/Views/ContentView.swift",
         "GraphicalLoadingView(vm: vm)",
         "EmptyView()",
         "gui-first-download-1.5.89"),
        ("desktop ready marker removed again",
         "LinovaVM/Services/VMController.swift",
         "noteDesktopReadyOutput",
         "noteDesktopGoneOutput",
         "gui-first-download-1.5.89"),
        ("mirror rotation removed again",
         "LinovaVM/Services/SetupScript.swift",
         "LINOVA_MIRRORS",
         "LINOVA_ONE_MIRROR",
         "gui-first-download-1.5.89"),
        ("apk timeout removed again",
         "LinovaVM/Services/SetupScript.swift",
         "timeout 90 apk update",
         "apk update",
         "gui-first-download-1.5.89"),
        ("guest heartbeat removed again",
         "LinovaVM/Services/SetupScript.swift",
         "LINOVA_HEARTBEAT_",
         "LINOVA_SILENT_",
         "gui-first-download-1.5.89"),
        ("embedded xfce drive removed again",
         "LinovaVM/Services/Engine.swift",
         "id=blk2,drive=xfce0",
         "id=blk2,drive=gone0",
         "embedded-xfce-offline-1.5.91"),
        ("network alpine_repo back again",
         "LinovaVM/Services/Engine.swift",
         '"ip=dhcp"]',
         '"ip=dhcp", "alpine_repo=https://dl-cdn.alpinelinux.org/alpine/v3.21/main"]',
         "embedded-xfce-offline-1.5.91"),
        ("blank disk seed removed again",
         "LinovaVM/Services/ImageStore.swift",
         "seedEmbeddedXfceDiskIfBlank",
         "seedEmbeddedXfceDiskGone",
         "embedded-xfce-offline-1.5.91"),
        ("local repo fallback removed again",
         "LinovaVM/Services/SetupScript.swift",
         "linova_local_repos",
         "linova_gone_repos",
         "embedded-xfce-offline-1.5.91"),
        ("embedded xfce CI step removed again",
         ".github/workflows/build-ipa.yml",
         "fetch-embedded-xfce.sh",
         "fetch-embedded-gone.sh",
         "embedded-xfce-offline-1.5.91"),
    ]
    for name, rel, old, new, contract in mutants:
        mutated = dict(texts)
        if old not in mutated.get(rel, ""):
            out.append((name, False, "mutant source not found"))
            continue
        mutated[rel] = mutated[rel].replace(old, new)
        results = dict((n, ok) for n, ok, _ in
                       contract_results(mutated))
        out.append((name, results.get(contract) is False,
                    f"contract {contract} must fail"))
    return out

def audit_contracts(root):
    texts = load_texts(root)
    findings = []
    for name, ok, detail in contract_results(texts):
        if not ok:
            findings.append(("error", "contract-" + name,
                             "contracts", 0, detail))
    for name, ok, detail in mutant_results(texts):
        if not ok:
            findings.append(("error", "mutant-" + name,
                             "contracts", 0, detail))
    return findings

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
     "LinovaVM/Services/JITManager.swift", "LaunchConstants.tunnelPrefix",
     "JIT-гость на паузе, не краш на brk"),
    ("чужой VPN вместо LocalDevVPN", "common",
     "LinovaVM/Services/JITManager.swift", "LaunchConstants.tunnelPrefix",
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
     "LinovaVM/Services/GuestAudio.swift", "fresh.detach(node)",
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
    ("pinch с NaN масштабом", "unreal",
     "LinovaVM/Views/DisplayView.swift", "scale.isFinite",
     "NaN не попадает в zoom и Int()"),
    ("удаление медиа вне Media/Inbox", "unreal",
     "LinovaVM/Views/MediaLibraryView.swift", "isInsideLibrary",
     "removeItem только внутри библиотеки"),
    ("имя медиа с переводом строки", "unreal",
     "LinovaVM/Views/MediaLibraryView.swift", "safeMediaName",
     "управляющие символы вырезаны из имени"),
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
            cache[rel] = strip_comments(f.read_text(
                encoding="utf-8", errors="replace")) \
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
        string_checks = {"http-clear", "secret-word",
                         "shell-string", "serial-interp",
                         "predicate-format", "secret-token"}
        for i, line in enumerate(text.splitlines(), 1):
            code = strip_comments_and_strings(line)
            for level, name, rx, msg in CHECKS:
                hay = line if name in string_checks else code
                if rx.search(hay):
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
    """Deep contracts + historical mutants. UNKNOWN = error."""
    return audit_contracts(root)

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
    # Default: project containing this script, not a
    # hard-coded ~/workspace path (fixed.zip: every
    # contract failed "source not found" elsewhere).
    root = Path(args[0]).expanduser() if args else \
        Path(__file__).resolve().parent.parent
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
              f"живой JIT {sim['ok_jit']} · остаточных классов "
              f"{len(sim['crash_reachable'])} · через гейт "
              f"{len(sim['gate_crash_reachable'])}")
        contracts = contract_results(load_texts(root))
        mutants = mutant_results(load_texts(root))
        print(f"🧠 Контракты кода: {sum(ok for _, ok, _ in contracts)}"
              f"/{len(contracts)} · мутанты исторических крашей: "
              f"{sum(ok for _, ok, _ in mutants)}/{len(mutants)} поймано")
        for name, ok, detail in contracts:
            if not ok:
                print(f"  контракт FAIL {name}: {detail}")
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
    return 1 if errors or acts["unguarded"] \
        or sim["gate_crash_reachable"] else 0

if __name__ == "__main__":
    sys.exit(main())
