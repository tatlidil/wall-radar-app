import Foundation

public enum NodePolicy {
    /// Seconds between analysed images, nil = stop the camera analysis and say so.
    public static func interval(_ heat: NodeStatus.Heat) -> TimeInterval? {
        switch heat { case .normal: 0.1; case .warm: 0.125; case .hot: 0.25; case .critical: nil }
    }
    /// The animal outline costs an extra model run; it goes first when the phone gets hot.
    public static func wantsAnimalOutline(_ heat: NodeStatus.Heat) -> Bool { heat == .normal || heat == .warm }

    /// A position on a floor that ARKit has not confirmed counts for less.
    public static let guessedFloorWeight: Float = 0.6

    /// ARKit documents about 1000 as a well lit scene. The limits below are starting values with hysteresis, to be
    /// checked in the real room; they only decide when to say "dark", never whether somebody is there.
    public static func light(ambientIntensity: Double, previous: NodeStatus.Light) -> NodeStatus.Light {
        let darkBelow: Double = previous == .dark ? 90 : 60, dimBelow: Double = previous == .ok ? 200 : 260
        return ambientIntensity < darkBelow ? .dark : ambientIntensity < dimBelow ? .dim : .ok
    }
}

/// Measured rate of events over the last few seconds.
public struct RateMeter: Sendable {
    private var times: [TimeInterval] = []
    public init() {}
    public mutating func tick(_ now: TimeInterval) { times.append(now); times.removeAll { now - $0 > 3 } }
    public func rate(at now: TimeInterval) -> Double {
        let recent = times.filter { now - $0 <= 3 }
        guard let first = recent.first, let last = recent.last, last > first else { return 0 }
        return Double(recent.count - 1) / max(last - first, now - first - 0.5)
    }
}
