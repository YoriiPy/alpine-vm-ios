import Foundation

/// 🧭 LaunchDecider + TunnelMonitor + ResourcePlanner
/// (Grok stability/combination guide, 2026-12-12).
///
/// Why: launch decisions were spread over VMController,
/// Engine, JITManager and Stability, and each place re-probed
/// the tunnel/debugger with its own getifaddrs walk — two
/// reads inside one decision could disagree (tunnel swapped
/// between them), which is exactly the VPN-swap crash class.
/// Now: TunnelMonitor takes ONE consistent snapshot,
/// LaunchDecider is a pure function inputs -> decision, and
/// VMController/Engine only execute it. Engine keeps its own
/// final gate right before qemu_init (last-moment truth),
/// but it asks the same decider instead of re-deriving rules.
///
/// ResourcePlanner is the single launch-resource pipeline:
/// governor -> AutoPilot -> safe mode -> TCI plan -> crash
/// ladder -> fitMemory. The order is the safety contract
/// (every shrink overrides the model); it used to live
/// inline in VMController.start where a future edit could
/// silently reorder it. Runtime FPS/thermal/resolution
/// decisions stay in DeviceGovernor/AutoPilot (they are
/// already pure and hysteresis lives in the controller);
/// the planner only owns the launch-time set.

/// One consistent read of tunnel + debugger state.
/// `stable` means the same 10.7.* tunnel identity has been
/// continuously present for >= 2.5 s (freshness gate from
/// the Grok root-cause report: a half-alive tunnel right
/// after LocalDevVPN off -> foreign VPN -> LocalDevVPN on
/// must not enter qemu_init).
struct TunnelSnapshot: Equatable {
    var tunnel: String
    var attached: Bool
    var ageSeconds: Double
    var live: Bool { tunnel.hasPrefix(LaunchConstants.tunnelPrefix) }
    var stable: Bool { live && ageSeconds >= LaunchConstants.tunnelStabilizationSeconds }
    var journalLine: String {
        "tunnel=\(tunnel) attached=\(attached) "
            + "tunnelAge=\(String(format: "%.1f", ageSeconds))s "
            + "stable=\(stable)"
    }
}

enum TunnelMonitor {
    /// Single snapshot: one interface walk + one sysctl,
    /// age from the same identity the walk just noted.
    /// Callers must not mix fields from two snapshots.
    static func snapshot() -> TunnelSnapshot {
        let tunnel = JITManager.tunnelState
        return TunnelSnapshot(
            tunnel: tunnel,
            attached: JITManager.isDebuggerAttachedNow,
            ageSeconds: JITManager.tunnelAgeLocked)
    }

    /// JIT-ready truth from a snapshot, same rule as
    /// JITManager.isReadyNow but without re-probing:
    /// extract engine is TCI-only (always "ready" to run),
    /// TXM (iOS 26+) needs debugger + live tunnel,
    /// pre-TXM entitlement JIT needs no tunnel.
    static func jitReady(_ s: TunnelSnapshot) -> Bool {
        if JITManager.engineKind == "extract" { return true }
        if #available(iOS 26.0, *) {
            return JITManager.hasJITEngine && s.attached && s.live
        }
        return JITManager.hasJITEngine
            && (JITManager.hasEntitlementJIT
                || (s.attached && s.live))
    }
}

enum LaunchDecider {
    struct Inputs {
        var snapshot: TunnelSnapshot
        var jitReady: Bool
        var hasJITEngine: Bool
        var canRunWithoutJIT: Bool
        /// iOS 26+ TXM: JIT engine fatals without debugger.
        var txm: Bool
        /// User/config forced slow mode for this launch.
        var forceTCI: Bool
        /// Explicit user override of the circuit breaker.
        var forceJIT: Bool
        /// CrashDoctor breaker reason present (script-death
        /// pattern): pause for user choice, never auto-TCI.
        var breakerTripped: Bool
        /// Image was just downloaded over the network:
        /// 15 s pause to restore LocalDevVPN first.
        var justDownloaded: Bool
        /// This start() continues a waitingJIT pause.
        var continuingAfterWait: Bool
        /// os_proc_available_memory in MB, 0 = unknown.
        var availableMB: Int
        var crashCount: Int
    }

    enum Decision: Equatable {
        case jit
        case tci(reason: String)
        /// Pause on the waitingJIT screen; `manualOnly`
        /// means only the user's Continue/Без JIT proceeds
        /// (post-download pause, breaker pause).
        case wait(reason: String, manualOnly: Bool,
                  countdown: Int)
        case error(String)
    }

    struct Verdict: Equatable {
        var decision: Decision
        /// Non-blocking warning shown in console (low
        /// available memory): fitMemory/preflight still
        /// decide hard refusal later, this only warns early
        /// and suggests the light profile.
        var warning: String?
        var journalLine: String
    }

    /// Pure decision. Order is the safety contract:
    /// post-download pause > JIT-only wait > breaker pause
    /// > forced TCI > live JIT > TCI fallback > error.
    /// Doubt about the tunnel always resolves to wait/TCI,
    /// never to entering qemu_init on a guess.
    static func decide(_ i: Inputs) -> Verdict {
        let warning: String? =
            (i.availableMB > 0 && i.availableMB < 1500)
            ? "⚠️ Доступной памяти мало (\(i.availableMB) МБ): "
                + "план будет ужат под бюджет, лёгкий профиль надёжнее."
            : nil
        func verdict(_ d: Decision, _ why: String) -> Verdict {
            Verdict(decision: d, warning: warning,
                    journalLine: "launch-decision \(why) "
                        + i.snapshot.journalLine
                        + " jitReady=\(i.jitReady) "
                        + "forceTCI=\(i.forceTCI) "
                        + "forceJIT=\(i.forceJIT) "
                        + "breaker=\(i.breakerTripped) "
                        + "availMB=\(i.availableMB) "
                        + "crashes=\(i.crashCount)")
        }
        if i.justDownloaded, !i.continuingAfterWait,
           i.hasJITEngine, !i.forceTCI {
            return verdict(
                .wait(reason: "Пауза 15 с.", manualOnly: true,
                      countdown: 15),
                "wait-post-download")
        }
        if !i.jitReady, !i.canRunWithoutJIT,
           i.hasJITEngine, i.txm {
            return verdict(
                .wait(reason: "Нет TCI. Нужен JIT.",
                      manualOnly: false, countdown: 0),
                "wait-jit-only-build")
        }
        let wantsJIT = i.jitReady && !i.forceTCI && i.hasJITEngine
        if wantsJIT, i.txm, !i.snapshot.stable {
            return verdict(
                .wait(reason: "Туннель свежий, жду стабилизацию.",
                      manualOnly: false, countdown: 3),
                "wait-tunnel-fresh")
        }
        if wantsJIT, !i.forceJIT, i.breakerTripped {
            return verdict(
                .wait(reason: "Пауза: проверь legacy.js.",
                      manualOnly: true, countdown: 0),
                "wait-breaker-pause")
        }
        if wantsJIT {
            return verdict(.jit, "jit")
        }
        if i.canRunWithoutJIT {
            return verdict(
                .tci(reason: i.forceTCI
                     ? "без JIT по выбору"
                     : "JIT не живой, медленный TCI"),
                "tci")
        }
        if i.hasJITEngine {
            // JIT-only build, JIT not ready, pre-TXM or
            // extract edge: honest error, never qemu_init.
            return verdict(
                .error("Нет TCI-движка. Нужен JIT."),
                "error-no-tci")
        }
        return verdict(
            .error("Движок не определён."), "error-no-engine")
    }

    /// Gather live inputs in one place so every caller
    /// decides from the same snapshot. `breakerReason` is
    /// passed in (CrashDoctor reads persisted history).
    static func liveInputs(forceTCI: Bool, forceJIT: Bool,
                           breakerTripped: Bool,
                           justDownloaded: Bool,
                           continuingAfterWait: Bool,
                           availableMB: Int) -> Inputs {
        let snap = TunnelMonitor.snapshot()
        let txm: Bool
        if #available(iOS 26.0, *) { txm = true } else {
            txm = false
        }
        return Inputs(
            snapshot: snap,
            jitReady: TunnelMonitor.jitReady(snap),
            hasJITEngine: JITManager.hasJITEngine,
            canRunWithoutJIT: JITManager.canRunWithoutJIT,
            txm: txm,
            forceTCI: forceTCI && JITManager.canRunWithoutJIT,
            forceJIT: forceJIT,
            breakerTripped: breakerTripped,
            justDownloaded: justDownloaded,
            continuingAfterWait: continuingAfterWait,
            availableMB: availableMB,
            crashCount: JITManager.qemuInitCrashCount)
    }
}

enum ResourcePlanner {
    struct Plan {
        var config: VMConfig
        /// Human reasons in application order, for console.
        var notes: [String]
        var ladderLevel: Int
    }

    /// The one launch-resource pipeline. Order is the
    /// safety contract and must not change casually:
    /// governor (heat/battery) -> AutoPilot (model, only
    /// inside governor bounds) -> safe mode -> maximal TCI
    /// plan -> crash ladder LAST for both modes -> fitMemory
    /// jetsam budget. Every later step only shrinks.
    static func launchPlan(config: VMConfig,
                           mode: EngineMode) -> Plan {
        var notes: [String] = []
        var plan = DeviceGovernor.launchPlan(config)
        if config.autoModeEnabled {
            plan = AutoPilot.launchPlan(plan, engineMode: mode)
        }
        if config.safeMode {
            plan = (config: Stability.safeModeConfig(plan.config),
                    reason: "безопасный режим: 1 ядро, до 512 МБ, программная графика")
            notes.append("[Безопасный режим включён]")
        }
        if mode == .tci {
            var slow = plan.config
            let thermal = ProcessInfo.processInfo.thermalState
            let coolEnough = thermal == .nominal
                || thermal == .fair
            let lightProfile = config.safeMode
                || config.profile == .cold
                || config.profile == .battery
            if coolEnough, !lightProfile,
               !ProcessInfo.processInfo.isLowPowerModeEnabled,
               ProcessInfo.processInfo.processorCount >= 6 {
                // Never raise above the user's chosen profile.
                slow.cpuOverride = min(slow.effectiveCores, 3)
            } else {
                slow.cpuOverride = min(slow.effectiveCores, 2)
            }
            slow.memoryMB = min(slow.memoryMB, 768)
            slow.jitCacheOverrideMB =
                min(slow.jitCacheOverrideMB ?? 32, 32)
            slow.soundEnabled = false
            slow.graphicsMode = .software
            if slow.displayWidth > 854 {
                slow.displayOverrideWidth = 854
                slow.displayOverrideHeight = 480
            }
            plan = (config: slow,
                    reason: "TCI: \(slow.effectiveCores) ядра, \(slow.memoryMB) МБ")
        }
        // Crash ladder LAST, for BOTH modes: each crash
        // shrinks the next launch whichever engine runs
        // (1.5.18: TCI repeated the identical crash config
        // while the marker claimed ladder=3).
        var ladderLevel = Stability.crashLadderLevel(
            crashCount: JITManager.qemuInitCrashCount)
        // Video 1.5.45: JIT attempt 3 died in qemu_init at
        // ladder 2 (cpu=max, USB/rng present, tb8/RAM512),
        // while the next launch at ladder 3 (cortex-a72,
        // minimal devices) passed qemu_init and reached the
        // VNC wait. Do not spend attempts 2-3 re-proving the
        // wider device set before the first proven boot:
        // a JIT retry after one qemu_init crash jumps
        // straight to the minimal shape, RAM floored at
        // 512 MB so the guest is not starved below the
        // working set that reached the kernel in 1.5.40.
        // 1.5.49 audit: minimal shape from the FIRST launch
        // before proven boot (wide cpu=max/USB/rng form died
        // in qemu_init on video while minimal passed), TCI
        // retry after a crash likewise; ladder capped at 3
        // before proven boot — level 4 has no network/display
        // and can never prove a login, a trap.
        // Exit from the minimal trap: minimal shape has no
        // USB input and (until 1.5.61) no entropy source, so
        // a guest that reaches the kernel but never login:
        // repeated the identical minimal launch forever —
        // login is the only exit and minimal itself could be
        // what blocks it. Two kernel-without-login launches
        // earn ONE wide attempt (crash ladder still applies
        // and caps at 3 pre-proven); the counter resets when
        // that wide launch actually starts (VMController),
        // so the cycle is 2 minimal -> 1 wide, never a
        // wide-only loop. Reset button clears it too.
        let kernelNoLogin = UserDefaults.standard.integer(
            forKey: "kernelNoLoginCount")
        let wideAttempt = !UserDefaults.standard.bool(
                forKey: "everProvenBoot")
            && kernelNoLogin >= 2
        let jitRetryMinimal = !wideAttempt
            && !UserDefaults.standard.bool(
                forKey: "everProvenBoot")
            && (mode == .jit
                || JITManager.qemuInitCrashCount >= 1)
        if jitRetryMinimal {
            ladderLevel = min(3, max(ladderLevel, 3))
        }
        if wideAttempt {
            notes.append("[Минимальная форма дважды дошла до ядра без логина: пробую полный набор устройств один раз]")
        }
        if ladderLevel > 0 {
            plan = Stability.crashLadderConfig(
                plan.config, level: ladderLevel)
            if jitRetryMinimal {
                plan.config.memoryMB = max(
                    plan.config.memoryMB, 512)
                notes.append("[Первый запуск до доказанного логина: минимальные устройства, cortex-a72, tb-size 8 МБ, RAM 512 МБ]")
            }
            notes.append("[Лестница восстановления после вылета qemu_init: ступень \(ladderLevel)/4, звук выкл]")
        }
        notes.append("[JIT/тепло: \(plan.reason)]")
        let fitted = Stability.fitMemory(plan.config, mode: mode)
        if let fitReason = fitted.reason {
            notes.append("[\(fitReason)]")
        }
        return Plan(config: fitted.config, notes: notes,
                    ladderLevel: ladderLevel)
    }
}
