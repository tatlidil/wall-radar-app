import Foundation

/// Offset between two clocks from ping/pong round trips, NTP style. The sample with the shortest round trip
/// in the window wins: queueing delay only ever makes a sample worse.
public struct ClockSync: Sendable {
    private struct Sample { var offset: Double; var roundTrip: Double }
    private var samples: [Sample] = []
    private let window: Int
    public init(window: Int = 20) { self.window = window }

    /// Remote minus local, seconds. nil until the first valid round trip.
    public var offset: Double? { best?.offset }
    /// The true offset is within ± this value of `offset`, whatever the path asymmetry.
    public var uncertainty: Double? { best.map { $0.roundTrip / 2 } }
    private var best: Sample? { samples.min { $0.roundTrip < $1.roundTrip } }

    /// t0 local send, t1 remote receive, t2 remote send, t3 local receive.
    public mutating func add(t0: Double, t1: Double, t2: Double, t3: Double) {
        let roundTrip = (t3 - t0) - (t2 - t1)
        guard t3 >= t0, t2 >= t1, roundTrip >= 0, roundTrip < 5 else { return }
        let sample = Sample(offset: ((t1 - t0) + (t2 - t3)) / 2, roundTrip: roundTrip)
        // Two honest samples of the same offset always overlap. If they don't, a clock was set: start again.
        if let best, abs(best.offset - sample.offset) > (best.roundTrip + sample.roundTrip) / 2 + 0.005 { samples.removeAll() }
        samples.append(sample)
        if samples.count > window { samples.removeFirst(samples.count - window) }
    }

    public func toLocal(_ remote: TimeInterval) -> TimeInterval? { offset.map { remote - $0 } }
}
