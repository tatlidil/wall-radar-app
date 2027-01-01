import Foundation

/// Every tunable in one place. Values marked "design" are choices checked only against the simulator in this
/// package; none of them is a measured accuracy.
public struct RadioConfig: Sendable, Equatable {
    /// Length of the quiet recording. Long enough for a 1 Hz emitter to visit all three advertising channels often.
    public var calibration: TimeInterval = 60
    /// After this long, links that never became quiet are left out instead of waited for.
    public var calibrationPatience: TimeInterval = 120
    /// Decision window. A person walks through a radio path in roughly 1...3 s, so 4 s holds a whole crossing.
    public var window: TimeInterval = 4
    /// Slow emitters get a longer window (still at least `minSamples`), never longer than this.
    public var maxWindow: TimeInterval = 6
    public var minSamples = 4
    /// Emitters heard less often than this (Hz) cannot fill the window.
    public var minRate = 0.8
    /// Three advertising channels (37, 38, 39: 2402, 2426, 2480 MHz) fade independently, so up to three quiet levels.
    public var maxLevels = 3
    /// 1 dB steps alone give 0.29 dB rms; receivers are never that steady, so do not trust a smaller spread than this.
    public var minSigma = 0.7
    /// An emitter whose spread around its own levels exceeds this in a quiet room is being carried or is useless.
    public var maxQuietSigma = 2.6
    /// In the calibration check one sample can add at most this many squared sigmas.
    public var squaredCap = 16.0
    /// Fused z to enter / leave "movement" (design; the quiet-hours test guards it).
    public var enterZ = 2.8
    public var leaveZ = 1.2
    public var enterHold: TimeInterval = 0.6
    public var leaveHold: TimeInterval = 2
    /// Assumed correlation of quiet noise between links. They share one receiver, so not treated as independent.
    public var linkCorrelation = 0.15
    /// Baseline follows temperature-like drift with this time constant, and only with samples from calm minutes.
    public var driftTime: TimeInterval = 300
    /// A sample may touch the baseline only when this much time before and after it was calm.
    public var driftGuard: TimeInterval = 30
    /// Beyond this total drift from the calibrated level the baseline is no longer trusted.
    public var maxDrift = 3.0
    /// Heavy packet loss on most links must last this long before the reading is suspended.
    public var lossHold: TimeInterval = 1
    /// A disturbed link that kept one level for this long (then confirmed by one more window) has changed, not moved (design).
    public var settledSpan: TimeInterval = 6
    /// A link off its quiet level for this long, and steady, is taken out of the reading: moved device or closed door.
    public var shiftAfter: TimeInterval = 90
    /// Phone must lie still this long before anything is measured.
    public var settle: TimeInterval = 4
    /// Check of the old baseline after the phone was touched.
    public var verify: TimeInterval = 8
    public init() {}
}

/// One received advertisement.
public struct RadioSample: Sendable, Equatable {
    /// Monotonic seconds.
    public var time: TimeInterval
    /// dBm.
    public var rssi: Double
    public init(time: TimeInterval, rssi: Double) { self.time = time; self.rssi = rssi }

    /// CoreBluetooth reports 127 when the RSSI was not available; 0 and above, and values under the receiver's noise
    /// floor, are not readings either.
    public static func isValid(_ rssi: Int) -> Bool { rssi < 0 && rssi > -110 }
}
