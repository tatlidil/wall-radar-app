import Foundation
import simd

/// What the positions of the last seconds say about a subject.
public enum Movement: Equatable, Sendable {
    /// Seen too briefly, or measured too coarsely, to tell.
    case unknown
    case still
    case moving
}

/// The one test for "moves" against "stands still". A measured position jitters even when nobody moves, so a change of
/// place counts only when it is larger than the measurement's own error, seen over a second or, for slow or coarsely
/// measured subjects, over up to three.
struct MovementTest {
    struct Sample: Sendable {
        var time: TimeInterval
        /// Measured position on the floor (x, z), not smoothed.
        var place: SIMD2<Float>
        /// Expected error of the position, metres.
        var sigma: Float
        var method: Placement.Method?
    }

    /// Seconds looked back, shortest first: a quick walker is noticed early, a slow one with more patience.
    static let spans: [TimeInterval] = [1, 1.7, 3]
    static let memory: TimeInterval = 3.05
    /// Less than this is swaying, stretching or a changed posture. Working value.
    static let minTravel: Float = 0.3
    /// A change of place must exceed the stated error of one position this many times ...
    static let sigmas: Float = 3
    /// ... and the speed its own standard error, taken from the scatter that is really there, this many times. With
    /// random jitter as large as stated, about one image in 20 000 to 100 000 then passes for movement (simulated).
    static let errors: Float = 5
    /// If slower movement than this could go unnoticed, the subject is not called still.
    static let blindSpeed: Float = 0.5

    private struct Line { var velocity: SIMD2<Float>, error: Float, limit: Float }

    /// Metres per second; 0 when standing still, nil when it cannot be told.
    static func speed(_ samples: [Sample]) -> Float? {
        guard let newest = samples.last else { return nil }
        // Two ways of measuring disagree by a constant; the jump between them is not a step somebody took.
        let same = samples.filter { $0.method == newest.method }
        let lines = spans.map { span in line(same.filter { newest.time - $0.time <= span + 0.02 }, span: span) }
        for case let line? in lines {
            let speed = simd_length(line.velocity)
            guard speed > line.limit else { continue }
            // Walked a moment ago, but the last second shows that it has stopped.
            if let last = lines[0], simd_length(last.velocity) + 2 * last.error < 0.2 { return 0 }
            return speed
        }
        guard let finest = lines.compactMap({ $0?.limit }).min(), finest <= blindSpeed else { return nil }
        return 0
    }

    /// Straight line through the positions, with the scatter around it as their real error.
    private static func line(_ samples: [Sample], span: TimeInterval) -> Line? {
        guard samples.count >= 5, let first = samples.first, let last = samples.last, last.time - first.time >= 0.7 * span else { return nil }
        let n = Float(samples.count), length = Float(last.time - first.time)
        let times = samples.map { Float($0.time - first.time) }
        let middle = times.reduce(0, +) / n, centre = samples.reduce(SIMD2<Float>.zero) { $0 + $1.place } / n
        var spread: Float = 0, along = SIMD2<Float>.zero
        for (t, s) in zip(times, samples) { spread += (t - middle) * (t - middle); along += (t - middle) * (s.place - centre) }
        guard spread > 0 else { return nil }
        let velocity = along / spread
        let squares = zip(times, samples).reduce(Float.zero) { $0 + simd_length_squared($1.1.place - centre - velocity * ($1.0 - middle)) }
        let scatter = max((squares / (2 * n - 4)).squareRoot(), 0.01)
        let sigma = samples.map(\.sigma).sorted()[samples.count / 2], error = scatter / spread.squareRoot()
        // From a handful of positions the scatter may come out too small by chance; then more is asked for.
        let caution = 1 + 6 / (2 * n - 4)
        return Line(velocity: velocity, error: error, limit: max(max(minTravel, sigmas * sigma) / length, errors * caution * error))
    }
}
