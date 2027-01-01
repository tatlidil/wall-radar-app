import Foundation
import simd

/// Tells "somebody is holding or moving the phone" from "the wall shook".
/// Turning lasts; an impact does not, so the median turn rate over a short window ignores impacts.
struct HandlingDetector {
    /// rad/s. A resting phone reads far below this, a hand moving it far above.
    static let turnRate = 0.05
    static let window = 0.4
    /// Slow slides and tilts that the gyro test misses.
    static let tilt = 2.5 * Double.pi / 180
    /// The phone must rest this long before it counts as put down.
    static let settle = 1.2

    private(set) var isHandled = true
    /// False while a fresh start is only waiting for the first second of rest.
    var isMoving: Bool { isHandled && handledSince != nil }
    /// The place or angle changed, so the old idea of quiet no longer holds.
    private(set) var needsCalibration = true
    private var rates: [(time: Double, value: Double)] = []
    private var gravity: SIMD3<Double>?
    private var reference: SIMD3<Double>?
    private var stillSince: Double?
    private var handledSince: Double?
    private var lastTime: Double?

    mutating func push(time: Double, acceleration: SIMD3<Double>, rotation: SIMD3<Double>) {
        let dt = lastTime.map { min(max(time - $0, 0), 0.1) } ?? 0
        lastTime = time
        gravity = gravity.map { $0 + (acceleration - $0) * (dt / (0.3 + dt)) } ?? acceleration
        rates.append((time, simd_length(rotation)))
        rates.removeAll { time - $0.time > Self.window }

        let turning = rates.count >= 5 && median(rates.map(\.value)) > Self.turnRate
        let tilted = angleFromReference > Self.tilt
        if turning || (tilted && !isHandled) {
            stillSince = nil
            isHandled = true
            if handledSince == nil { handledSince = time }
            if tilted { needsCalibration = true }
            return
        }
        guard isHandled else { return }
        if stillSince == nil { stillSince = time }
        guard let still = stillSince, time - still >= Self.settle else { return }
        // A quick nudge that left the phone where it was does not cost a new calibration.
        if let since = handledSince, still - since > 1 || angleFromReference > 1 * Double.pi / 180 { needsCalibration = true }
        isHandled = false; handledSince = nil; stillSince = nil
        if needsCalibration { reference = gravity }
    }

    mutating func calibrationRestarted() { needsCalibration = false }

    /// Screen plane nearly level: lying on something, not leaning on a wall.
    var isLyingFlat: Bool {
        guard let g = gravity, simd_length(g) > 0.5 else { return false }
        return abs(simd_normalize(g).z) > 0.94
    }

    private var angleFromReference: Double {
        guard let a = gravity, let b = reference, simd_length(a) > 0.1, simd_length(b) > 0.1 else { return 0 }
        return acos(min(1, max(-1, simd_dot(simd_normalize(a), simd_normalize(b)))))
    }
}
