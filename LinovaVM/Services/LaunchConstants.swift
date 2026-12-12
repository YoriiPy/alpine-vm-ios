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
    /// CrashDoctor flags a JIT crash as fresh-tunnel
    /// when the marker tunnelAge is below this.
    static let freshTunnelDiagnosisSeconds = 10
}
