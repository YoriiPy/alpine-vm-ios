import Foundation

/// Single source for launch-gate magic values (Grok
/// code-quality guide 2026-12-12). Before this, the
/// LocalDevVPN prefix and the 2.5 s tunnel-freshness
/// threshold were literals copied across JITManager,
/// LaunchDecider and CrashDoctor — changing one copy
/// silently desynced the gate from the diagnosis.
/// Contract: every gate/diagnosis check of the tunnel
/// uses these; user-facing text may still spell 10.7.*.
enum LaunchConstants {
    /// LocalDevVPN tunnel address prefix. A foreign VPN
    /// utun never carries it, which is what makes the
    /// prefix a liveness proof rather than a guess.
    static let tunnelPrefix = "10.7."
    /// Seconds the same 10.7.* identity must be present
    /// continuously before JIT may enter qemu_init.
    /// After a VPN swap the utun rises before StikDebug's
    /// debugserver answers brk; 2.5 s covers that gap.
    static let tunnelStabilizationSeconds: Double = 2.5
    /// Max silence between tunnel observations before the
    /// identity clock restarts (app frozen/backgrounded).
    /// Must stay above the slowest poll cadence (2 s when
    /// no JIT guest runs, plus timer tolerance/latency):
    /// at 1 s every 2 s poll restarted the age, it never
    /// reached 2.5 s and JIT sat forever on the fresh-
    /// tunnel wait (fixed-0f8a28f1.zip, 2026-12-13).
    static let tunnelObservationGapNs: UInt64 = 3_000_000_000
    /// CrashDoctor flags a JIT crash as fresh-tunnel
    /// when the marker tunnelAge is below this.
    static let freshTunnelDiagnosisSeconds = 10
}
