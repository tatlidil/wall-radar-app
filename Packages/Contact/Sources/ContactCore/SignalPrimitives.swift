import Foundation

/// Second-order Butterworth section (RBJ cookbook), direct form II transposed.
struct Biquad {
    enum Shape { case lowPass, highPass }
    private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    private var z1 = 0.0, z2 = 0.0

    init(_ shape: Shape, cutoff: Double, rate: Double) {
        // Keep the corner under Nyquist if a device delivers a slower stream than asked.
        let w = 2 * Double.pi * min(cutoff, rate * 0.45) / rate
        let c = cos(w), alpha = sin(w) / (2 * 0.5.squareRoot())
        let a0 = 1 + alpha
        switch shape {
        case .lowPass: b0 = (1 - c) / 2; b1 = 1 - c; b2 = b0
        case .highPass: b0 = (1 + c) / 2; b1 = -(1 + c); b2 = b0
        }
        b0 /= a0; b1 /= a0; b2 /= a0
        a1 = -2 * c / a0; a2 = (1 - alpha) / a0
    }

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// Settle as if `x` had been the input forever, so a restart does not ring like an impact.
    mutating func prime(_ x: Double) {
        let y = x * (b0 + b1 + b2) / (1 + a1 + a2)
        z2 = b2 * x - a2 * y
        z1 = b1 * x - a1 * y + z2
    }
}

/// Mean over the last n values.
struct MovingMean {
    private var ring: [Double]
    private var next = 0
    private(set) var filled = 0
    init(count: Int) { ring = Array(repeating: 0, count: max(1, count)) }
    var isFull: Bool { filled == ring.count }
    mutating func push(_ x: Double) -> Double {
        ring[next] = x
        next = (next + 1) % ring.count
        filled = min(filled + 1, ring.count)
        return ring.prefix(filled).reduce(0, +) / Double(filled)
    }
    mutating func reset() { next = 0; filled = 0 }
}

func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return .nan }
    let s = values.sorted(), n = s.count
    return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
}

/// What "quiet" looks like now: sliding median and spread of a level in dB.
/// A median ignores steps as long as they fill less than half of the window.
struct RobustBaseline {
    /// Seconds between stored values, and how many are kept (20 s).
    static let spacing = 0.05
    static let capacity = 400

    private var ring: [Double] = []
    private var next = 0
    private var lastStored = -Double.infinity
    private var sinceUpdate = 0
    private(set) var center = Double.nan
    private(set) var spread = Double.nan
    var count: Int { ring.count }

    mutating func push(_ value: Double, at time: Double) {
        guard time - lastStored >= Self.spacing * 0.98 else { return }
        lastStored = time
        if ring.count < Self.capacity { ring.append(value) } else { ring[next] = value; next = (next + 1) % Self.capacity }
        sinceUpdate += 1
        guard ring.count >= 10, sinceUpdate >= 5 || center.isNaN else { return }
        sinceUpdate = 0
        center = median(ring)
        spread = 1.4826 * median(ring.map { abs($0 - center) })
    }

    mutating func reset() { self = RobustBaseline() }
}
