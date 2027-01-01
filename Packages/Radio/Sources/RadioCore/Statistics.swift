import Foundation

enum Stats {
    static func mean(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }

    static func variance(_ v: [Double]) -> Double {
        guard v.count > 1 else { return 0 }
        let m = mean(v)
        return v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count - 1)
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted(), h = s.count / 2
        return s.count % 2 == 1 ? s[h] : (s[h - 1] + s[h]) / 2
    }

    /// Upper tail probability of a standard normal.
    static func upperTail(_ z: Double) -> Double { 0.5 * erfc(z / 2.0.squareRoot()) }

    /// Inverse of `upperTail`, by bisection (called a few times per second). Not below -3.
    static func zScore(upperTail p: Double) -> Double {
        var lo = -3.0, hi = maxZ
        for _ in 0..<50 {
            let mid = (lo + hi) / 2
            if upperTail(mid) > p { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    static let maxZ = 12.0

    /// Wilson-Hilferty: the cube root of a gamma-like positive average is close to normal. Turns an average of squared
    /// deviations with known quiet mean and variance into a z score with a usable upper tail.
    static func gammaZ(_ value: Double, mean: Double, variance: Double) -> Double {
        let shape = max(mean * mean / max(variance, 1e-9), 0.5)
        let c = 1 / (9 * shape)
        let z = (cbrt(max(value, 0) / mean) - (1 - c)) / c.squareRoot()
        return min(max(z, -maxZ), maxZ)
    }

    /// Average without the single largest value once there are enough samples; one corrupted packet is not evidence.
    static func trimmedMean(_ v: ArraySlice<Double>) -> Double {
        guard v.count >= 6, let top = v.max() else { return v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
        return (v.reduce(0, +) - top) / Double(v.count - 1)
    }

    /// Between-block over within-block variance of raw values in blocks of `length` seconds; near 1 when order in time
    /// carries no information, larger when the level wanders from second to second.
    static func wander(_ s: [RadioSample], length: TimeInterval) -> Double {
        guard let t0 = s.first?.time else { return 1 }
        let blocks = Dictionary(grouping: s) { Int(($0.time - t0) / length) }.values.map { $0.map(\.rssi) }.filter { $0.count >= 2 }
        let n = blocks.reduce(0) { $0 + $1.count }
        guard blocks.count >= 4, n > blocks.count + 4 else { return 1 }
        let grand = mean(blocks.flatMap { $0 })
        var between = 0.0, within = 0.0
        for b in blocks {
            let m = mean(b)
            between += Double(b.count) * (m - grand) * (m - grand)
            within += b.reduce(0) { $0 + ($1 - m) * ($1 - m) }
        }
        return (between / Double(blocks.count - 1)) / max(within / Double(n - blocks.count), 0.08)
    }
}
