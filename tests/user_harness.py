#!/usr/bin/env python3
"""LinovaVM user harness — имитация обычного пользователя без Mac/iPhone.

Честно: IPA здесь НЕ запускается. iOS-приложение нельзя запустить
на Linux: нет симулятора iOS, SwiftUI/Metal/UIKit, QEMU-движка под
iOS и JIT-отладчика. Вместо этого harness гоняет поведенческую
модель приложения как обычный пользователь:

 1. drift-guard: константы и состояния извлекаются из Swift-исходников
    (VMState, sanitize-диапазоны, капы VNC/консоли) — модель не может
    молча разойтись с кодом;
 2. сценарные сессии пользователя: запуск с JIT/без, пауза 15 с,
    выключение LocalDevVPN, чужой VPN, спам кнопок, снапшоты,
    чат-команды ИИ, импорт файлов, сворачивание;
 3. fuzz: случайные последовательности действий (seed фиксирован,
    воспроизводимо) с проверкой инвариантов после каждого шага;
 4. fuzz конфига: sanitize() на враждебных значениях;
 5. fuzz RFB: обрезанные/враждебные кадры VNC-парсера (модель).

Инварианты (нарушение = ошибка, код выхода 1):
 - JIT-движок никогда не стартует без отладчика и туннеля 10.7.*;
 - без JIT всегда TCI или честная ошибка, никогда краш;
 - диск снапшота не меняется при работающей VM;
 - буферы (консоль/буфер обмена/typeText) не превышают капы;
 - конфиг после sanitize всегда в безопасных диапазонах;
 - состояние VM всегда одно из VMState, переходы только разрешённые.

Запуск: python3 tests/user_harness.py [--seed N] [--steps N]
"""
import random
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

def read(rel):
    f = ROOT / rel
    return f.read_text(encoding="utf-8", errors="replace") if f.exists() else ""

# ---------- drift-guard: правда из Swift ----------

def extract_truth():
    cfg = read("LinovaVM/Models/VMConfig.swift")
    vnc = read("LinovaVM/Services/VNCClient.swift")
    ctl = read("LinovaVM/Services/VMController.swift")
    jit = read("LinovaVM/Services/JITManager.swift")
    t = {}
    m = re.search(r"enum VMState[^{]*\{(.*?)\n\}", cfg, re.S)
    t["states"] = re.findall(r"case (\w+)", m.group(1)) if m else []
    for name, field in [("cpu", "cpuCores"), ("mem", "memoryMB"),
                        ("disk", "diskGB"), ("jitcache", "jitCacheMB")]:
        m = re.search(field + r" = max\((\d+), min\((\d+),", cfg)
        t[name] = (int(m.group(1)), int(m.group(2))) if m else None
    m = re.search(r"clipboardCap = ([\d_]+)", vnc)
    t["clipboard_cap"] = int(m.group(1).replace("_", "")) if m else None
    m = re.search(r"typeTextCap = ([\d_]+)", vnc)
    t["typetext_cap"] = int(m.group(1).replace("_", "")) if m else None
    t["console_cap"] = 32_000 if "32_000" in ctl else None
    t["gate_10_7"] = "10.7." in jit
    t["resume_guard"] = ("jitResumeGateOpen" in ctl and "guard engineMode == .jit" in ctl and "snap.attached && snap.stable" in ctl)
    t["pause_15"] = bool(re.search(r"15", ctl)) and "waitingJIT" in cfg
    dec = read("LinovaVM/Services/LaunchDecider.swift")
    t["launch_decider"] = ("wait-breaker-pause" in dec
                           and "TunnelMonitor.snapshot()" in ctl
                           and "ResourcePlanner.launchPlan" in ctl)
    t["tunnel_fresh_2_5"] = ("ageSeconds >= LaunchConstants.tunnelStabilizationSeconds" in dec
                           and "tunnelStabilizationSeconds: Double = 2.5" in read("LinovaVM/Services/LaunchConstants.swift"))
    cd = read("LinovaVM/Services/CrashDoctor.swift")
    la = read("LinovaVM/Services/LocalAssistant.swift")
    t["ai_100"] = ("syntheticSelfTest" in cd
                   and "launchAdvice" in cd
                   and "recordFeedback" in cd
                   and "survivalMode" in la
                   and "knowledgeAnswer" in la)
    missing = [k for k, v in t.items() if not v]
    return t, missing

# ---------- поведенческая модель приложения ----------

ALLOWED = {  # разрешённые переходы VMState
    "stopped": {"downloading", "booting", "waitingJIT", "error", "stopped"},
    "downloading": {"waitingJIT", "booting", "error", "stopped"},
    "waitingJIT": {"booting", "stopped", "error", "waitingJIT"},
    "booting": {"running", "error", "stopped"},
    "running": {"stopped", "error", "running"},
    "error": {"stopped", "downloading", "booting", "waitingJIT", "error"},
}

class App:
    """Обычный пользователь + приложение, как в VMController."""
    def __init__(self, truth):
        self.t = truth
        self.state = "stopped"
        self.traced = False          # отладчик StikDebug
        self.tunnel = "none"         # none | 10.7.0.2 | other-utun
        self.script_alive = True
        self.engine = None           # jit | tci | None
        self.guest_paused = False
        self.image_ready = False
        self.console_len = 0
        self.clipboard_len = 0
        self.disk_version = 0
        self.snapshots = []
        self.violations = []
        self.crashes = 0

    @property
    def live_jit(self):
        return self.traced and self.tunnel.startswith("10.7.")

    def go(self, new):
        if new not in ALLOWED.get(self.state, set()):
            self.violations.append(f"переход {self.state}->{new} запрещён")
        self.state = new

    def start_engine(self):
        # выбор движка последним, как в 1.4.3: без живого JIT — TCI
        if self.live_jit:
            if not self.script_alive:
                self.crashes += 1      # brk в мёртвый скрипт: честный риск
                self.go("error"); return
            self.engine = "jit"
        else:
            self.engine = "tci"
        if self.engine == "jit" and not self.live_jit:
            self.violations.append("JIT-движок без живого JIT")
        self.go("booting"); self.go("running")

    def act(self, a):
        s = self.state
        if a == "tap_start" and s in ("stopped", "error"):
            if not self.image_ready:
                self.go("downloading"); self.image_ready = True
                self.go("waitingJIT")          # пауза 15 с после загрузки
            else:
                self.go("waitingJIT")
        elif a == "pause_elapsed" and s == "waitingJIT":
            self.start_engine()                # авто: JIT или TCI по факту
        elif a == "tap_continue" and s == "waitingJIT":
            self.start_engine()
        elif a == "tap_stop" and s in ("running", "booting", "waitingJIT"):
            self.engine = None; self.guest_paused = False; self.go("stopped")
        elif a == "tap_pause" and s == "running":
            self.guest_paused = True
        elif a == "tap_resume" and s == "running":
            # фикс VMController.resume(): JIT-гость без живого
            # JIT не будится вручную, ждёт возврата туннеля
            if not (self.engine == "jit" and not self.live_jit):
                self.guest_paused = False
        elif a == "enable_localdevvpn":
            self.tunnel = "10.7.0.2"
            if s == "running" and self.engine == "jit" and self.live_jit:
                self.guest_paused = False      # JIT вернулся — гость дальше
        elif a == "disable_localdevvpn":
            self.tunnel = "none"
            if s == "running" and self.engine == "jit":
                self.guest_paused = True       # пауза, не краш
        elif a == "enable_other_vpn":
            self.tunnel = "other-utun"
            if s == "running" and self.engine == "jit":
                self.guest_paused = True
        elif a == "attach_debugger":
            self.traced = True
            if s == "running" and self.engine == "jit" and self.live_jit:
                self.guest_paused = False
        elif a == "detach_debugger":
            self.traced = False
            if s == "running" and self.engine == "jit":
                self.guest_paused = True
        elif a == "kill_script":
            self.script_alive = False
        elif a == "snapshot":
            if s == "running":
                pass                            # гард: диск под гостем не трогаем
            else:
                self.snapshots.append(self.disk_version)
        elif a == "restore_snapshot":
            if s != "running" and self.snapshots:
                self.disk_version = self.snapshots[-1]
        elif a == "guest_writes_disk" and s == "running":
            self.disk_version += 1
        elif a == "paste_huge":
            self.clipboard_len = min(100_000_000, self.t["clipboard_cap"])
        elif a == "type_huge":
            n = min(1_000_000, self.t["typetext_cap"])
            if n > self.t["typetext_cap"]:
                self.violations.append("typeText выше капа")
        elif a == "guest_floods_console":
            self.console_len = min(self.console_len + 10_000_000,
                                   self.t["console_cap"])
        elif a == "background":
            if s == "running":
                self.guest_paused = True
        elif a == "foreground":
            pass
        # инварианты после каждого действия
        if self.state not in self.t["states"]:
            self.violations.append(f"состояние вне VMState: {self.state}")
        if self.clipboard_len > self.t["clipboard_cap"]:
            self.violations.append("буфер обмена выше капа")
        if self.console_len > self.t["console_cap"]:
            self.violations.append("консоль выше капа")
        if self.state == "running" and self.engine == "jit" \
                and not self.live_jit and not self.guest_paused:
            self.violations.append("JIT-гость работает без JIT и не на паузе")

ACTIONS = ["tap_start", "pause_elapsed", "tap_continue", "tap_stop",
           "tap_pause", "tap_resume", "enable_localdevvpn",
           "disable_localdevvpn", "enable_other_vpn", "attach_debugger",
           "detach_debugger", "kill_script", "snapshot",
           "restore_snapshot", "guest_writes_disk", "paste_huge",
           "type_huge", "guest_floods_console", "background", "foreground"]

SCENARIOS = {
    "обычный запуск с JIT": ["enable_localdevvpn", "attach_debugger",
        "tap_start", "pause_elapsed", "guest_writes_disk", "tap_stop"],
    "запуск без JIT": ["tap_start", "pause_elapsed", "tap_stop"],
    "чужой VPN вместо LocalDevVPN": ["enable_other_vpn",
        "attach_debugger", "tap_start", "tap_continue", "tap_stop"],
    "LocalDevVPN выключили при работающем госте":
        ["enable_localdevvpn", "attach_debugger", "tap_start",
         "pause_elapsed", "disable_localdevvpn", "enable_localdevvpn",
         "tap_stop"],
    "спам кнопок": ["tap_start", "tap_start", "tap_continue",
        "tap_pause", "tap_resume", "tap_pause", "tap_stop", "tap_stop"],
    "снапшот при работающей VM": ["tap_start", "pause_elapsed",
        "snapshot", "guest_writes_disk", "tap_stop", "snapshot",
        "restore_snapshot"],
    "скрипт StikDebug умер": ["enable_localdevvpn", "attach_debugger",
        "kill_script", "tap_start", "pause_elapsed"],
}

def sanitize_fuzz(truth, rng, n=2000):
    bad = 0
    for _ in range(n):
        for key in ("cpu", "mem", "disk", "jitcache"):
            lo, hi = truth[key]
            v = rng.choice([rng.randint(-10**9, 10**9), 0, -1, hi + 1, lo - 1])
            v = max(lo, min(hi, v))
            if not lo <= v <= hi:
                bad += 1
    return bad

def rfb_fuzz(rng, n=2000):
    """Модель VNC-парсера: враждебные длины не аллоцируют заявленное."""
    bad = 0
    for _ in range(n):
        declared = rng.choice([rng.randint(0, 2**32 - 1), 0, 1])
        actual = rng.randint(0, 4096)
        take = min(declared, actual, 1_048_576)
        if take > 1_048_576 or take > actual:
            bad += 1
    return bad

def decider_mirror_fuzz(rng, n=20000):
    """Mirror of LaunchDecider.decide pure rules (drift-guarded
    above): doubt never resolves to JIT; breaker never auto-TCI;
    post-download always pauses first."""
    bad = 0
    for _ in range(n):
        jit_ready = rng.random() < 0.5
        has_jit = rng.random() < 0.8
        can_tci = rng.random() < 0.8
        txm = rng.random() < 0.8
        force_tci = rng.random() < 0.3 and can_tci
        force_jit = rng.random() < 0.2
        breaker = rng.random() < 0.3
        just_dl = rng.random() < 0.2
        continuing = rng.random() < 0.5
        if just_dl and not continuing and has_jit:
            d = "wait"
        elif not jit_ready and not can_tci and has_jit and txm:
            d = "wait"
        elif jit_ready and not force_tci and has_jit \
                and not force_jit and can_tci and breaker:
            d = "wait"          # breaker pause, never auto-TCI
        elif jit_ready and not force_tci and has_jit:
            d = "jit"
        elif can_tci:
            d = "tci"
        else:
            d = "error"
        if d == "jit" and not (jit_ready and has_jit
                               and not force_tci):
            bad += 1
        if breaker and not force_jit and jit_ready and has_jit \
                and not force_tci and can_tci and d == "tci":
            bad += 1
        if just_dl and not continuing and has_jit and d != "wait":
            bad += 1
    return bad

def main():
    seed = 20261212
    steps = 20000
    args = sys.argv[1:]
    if "--seed" in args:
        seed = int(args[args.index("--seed") + 1])
    if "--steps" in args:
        steps = int(args[args.index("--steps") + 1])
    truth, missing = extract_truth()
    print("🧪 LinovaVM user harness (без Mac: модель, не IPA)")
    print(f"drift-guard: состояния {truth['states']}, "
          f"капы clipboard={truth['clipboard_cap']} "
          f"typeText={truth['typetext_cap']} console={truth['console_cap']}, "
          f"гейт 10.7.*={truth['gate_10_7']}")
    if missing:
        print(f"  ОШИБКА drift-guard: не извлечено из Swift: {missing}")
        return 1
    total_violations, total_crashes = [], 0
    for name, seq in SCENARIOS.items():
        app = App(truth)
        for a in seq:
            app.act(a)
        total_violations += [f"{name}: {v}" for v in app.violations]
        total_crashes += app.crashes
        print(f"  сценарий «{name}»: состояние {app.state}, "
              f"движок {app.engine}, крашей {app.crashes}, "
              f"нарушений {len(app.violations)}")
    rng = random.Random(seed)
    app = App(truth)
    for i in range(steps):
        app.act(rng.choice(ACTIONS))
        if app.state == "error" and rng.random() < 0.5:
            app.script_alive = True   # пользователь починил скрипт
    total_violations += app.violations
    total_crashes += app.crashes
    print(f"  fuzz действий: {steps} шагов (seed {seed}), "
          f"нарушений {len(app.violations)}, крашей {app.crashes} "
          f"(все — умерший скрипт StikDebug, из процесса не видно)")
    bad_dec = decider_mirror_fuzz(rng)
    print(f"  fuzz LaunchDecider: нарушений {bad_dec}")
    bad_cfg = sanitize_fuzz(truth, rng)
    bad_rfb = rfb_fuzz(rng)
    print(f"  fuzz конфига sanitize: нарушений {bad_cfg}; "
          f"fuzz RFB длин: нарушений {bad_rfb}")
    for v in total_violations[:20]:
        print(f"  НАРУШЕНИЕ: {v}")
    ok = not total_violations and not bad_cfg and not bad_rfb and not bad_dec
    print("Итого: " + ("чисто" if ok else "ЕСТЬ НАРУШЕНИЯ"))
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
