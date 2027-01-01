import Foundation

/// Tells from raw accelerometer values (in g) whether the phone lies still. Works at any sample rate.
public struct StillnessGate: Sendable {
    /// A hand-held phone shakes by tens of milli-g; one lying on a table stays within a few.
    public var shake = 0.025
    /// Tilt or slow turning: change of the slow average, in g (0.03 g is about 1.7 degrees).
    public var tilt = 0.03
    /// Still means no shake for this long.
    public var hold: TimeInterval = 1
    public private(set) var isStill = false
    private var slow: SIMD3<Double>?
    private var anchor: SIMD3<Double>?
    private var lastTime: TimeInterval?
    private var quietSince: TimeInterval?

    public init() {}

    @discardableResult
    public mutating func add(_ a: SIMD3<Double>, time: TimeInterval) -> Bool {
        // After a gap in the sensor nothing is known about the phone.
        guard let s = slow, let last = lastTime, time - last < 1, time >= last else {
            slow = a; anchor = a; lastTime = time; quietSince = time; isStill = false
            return isStill
        }
        lastTime = time
        let k = 1 - exp(-(time - last) / 0.5)
        let next = s + (a - s) * k
        slow = next
        if length(a - s) > shake || length(next - (anchor ?? next)) > tilt {
            quietSince = nil; anchor = next; isStill = false
        } else {
            if quietSince == nil { quietSince = time; anchor = next }
            if time - quietSince! >= hold { isStill = true }
        }
        return isStill
    }

    private func length(_ v: SIMD3<Double>) -> Double { (v * v).sum().squareRoot() }
}
