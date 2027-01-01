import Foundation

/// Turns accelerometer and gyroscope magnitudes into "the phone is being moved", with a release delay long
/// enough for the audio that was recorded during the movement to pass through the processor.
public struct PhoneStillness: Sendable {
    /// g, gravity removed. Above sensor noise and footsteps on a table, below any handling.
    public var accelerationLimit = 0.03
    /// rad/s. Hand tremor alone exceeds this, so a phone held in the hand counts as moving.
    public var rotationLimit = 0.05
    public var holdSeconds = 0.6
    private var movingUntil = -Double.infinity

    public init() {}

    public mutating func update(time: Double, acceleration: Double, rotation: Double) -> Bool {
        if acceleration > accelerationLimit || rotation > rotationLimit { movingUntil = time + holdSeconds }
        return time < movingUntil
    }
}

/// Watches the motion sensor itself: with access refused or the sensor silent, nobody knows whether the phone rests,
/// and that must be said instead of taken for "still".
public struct StillnessMonitor: Sendable {
    /// Seconds without a sample after which the sensor no longer counts.
    public static let patience = 2.0
    private var stillness = PhoneStillness()
    private var moving = false
    private var last: Double
    private var isReporting = false

    /// Times are seconds since boot, the clock of the motion samples.
    public init(startedAt: Double) { last = startedAt }

    /// "The phone is being moved" when that changed or was unknown before, otherwise nil.
    public mutating func sample(time: Double, acceleration: Double, rotation: Double) -> Bool? {
        let new = stillness.update(time: time, acceleration: acceleration, rotation: rotation)
        let fresh = !isReporting || time - last > Self.patience
        last = time; isReporting = true
        defer { moving = new }
        return fresh || new != moving ? new : nil
    }

    /// Whether the sensor can vouch for the phone at this moment. The first two seconds count as yes.
    public func isKnown(at now: Double) -> Bool { now - last <= Self.patience }
}
