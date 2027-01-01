import Foundation
import simd

/// A step makes a wall ring at one pitch for a few hundredths of a second, mostly along one direction. The sensor's own noise
/// fills every pitch and direction. So the vibration is compared with short dying tones of several pitches along several
/// directions, and the best match shows a step much more clearly than the plain strength does. Which one fits depends on the
/// wall, so all are watched, each against its own quiet.
struct VibrationBank {
    /// Hz. Heavy floors ring low, light walls high. Hand tremor and body sway lie below all of them.
    static let tones: [Double] = [10, 14, 19, 24, 29, 34, 39, 44]
    /// Seconds in which the ringing dies away to a third.
    static let decay = 0.04
    /// The phone's axes and the lines half-way between them.
    static let directions: [SIMD3<Float>] = {
        let d = Float(1 / 3.0.squareRoot())
        return [[1, 0, 0], [0, 1, 0], [0, 0, 1], [d, d, d], [d, d, -d], [d, -d, d], [-d, d, d]]
    }()
    /// Time over which the usual level is learned.
    private static let memory = 8.0

    private let rate: Double
    private let pitches: [Double]
    private var filters: [[Biquad]]
    /// Cosine and sine of each dying tone, one after the other.
    private var tone: [SIMD2<Float>] = []
    private let length: Int
    private var past: [SIMD3<Float>]
    private var next = 0
    private var settled = 0
    /// Match of the newest stretch with each channel, g². Channels of one tone lie together.
    private(set) var energy: [Float]
    /// What it usually is.
    private(set) var quiet: [Float]
    var count: Int { energy.count }
    /// Seconds by which `energy` lags behind the start of a step.
    var lag: Double { Double(length - 1) / rate }

    init(rate: Double) {
        self.rate = rate
        // Above that, a tone cannot be told from its mirror image below half the rate.
        pitches = Self.tones.filter { $0 < rate * 0.46 }
        let section = Biquad(.highPass, cutoff: 7, rate: rate)
        filters = Array(repeating: [section, section], count: 3)
        length = max(4, Int((rate * 3 * Self.decay).rounded()))
        past = Array(repeating: .zero, count: length)
        for f in pitches {
            let weights = (0..<length).map { k -> SIMD2<Double> in
                let t = Double(k) / rate, a = exp(-t / Self.decay)
                return [a * cos(2 * .pi * f * t), a * sin(2 * .pi * f * t)]
            }
            tone += weights.map { SIMD2<Float>($0) }
        }
        energy = Array(repeating: 0, count: pitches.count * Self.directions.count)
        quiet = energy
    }

    /// After a hole in the data: start the filters at rest, keep what quiet looks like.
    mutating func restart(at a: SIMD3<Double>) {
        for axis in 0..<3 { filters[axis][0].prime(a[axis]); filters[axis][1].prime(0) }
        for i in past.indices { past[i] = .zero }
        next = 0
    }

    mutating func forgetQuiet() { settled = 0 }

    /// - Returns: the acceleration without gravity and slow swaying.
    @discardableResult
    mutating func filter(_ a: SIMD3<Double>) -> SIMD3<Double> {
        var v = SIMD3<Double>()
        for axis in 0..<3 { v[axis] = filters[axis][1].process(filters[axis][0].process(a[axis])) }
        past[next] = SIMD3<Float>(v)
        next = next + 1 == length ? 0 : next + 1
        let directions = Self.directions
        for p in pitches.indices {
            var c = SIMD3<Float>(), s = SIMD3<Float>()
            // `next` is the oldest sample now, where the step would have begun.
            for k in 0..<length {
                let i = next + k, x = past[i < length ? i : i - length], w = tone[p * length + k]
                c += w.x * x; s += w.y * x
            }
            for (d, direction) in directions.enumerated() {
                let a = simd_dot(c, direction), b = simd_dot(s, direction)
                energy[p * directions.count + d] = a * a + b * b
            }
        }
        return v
    }

    /// Call after `filter` while the phone rests. Loud moments count, but at most as four quiet ones, so steps hardly raise
    /// the usual level and a machine that was switched on does within seconds.
    mutating func learnQuiet() {
        settled += 1
        let k = Float(max(1 / Double(settled), 1 / (Self.memory * rate)))
        for i in energy.indices {
            quiet[i] = settled == 1 ? energy[i] : quiet[i] + k * (min(energy[i], 4 * quiet[i]) - quiet[i])
        }
    }

    /// Energy near each tone over all axes, dB over 1 g², lowest first.
    var spectrum: [Double] {
        pitches.indices.map { p in
            let i = p * Self.directions.count
            return 10 * log10(Double(energy[i] + energy[i + 1] + energy[i + 2]) + 1e-15)
        }
    }

    /// How far the best match stands above its usual level, dB.
    var level: Double {
        var best: Float = 0
        for i in energy.indices where quiet[i] > 0 { best = max(best, energy[i] / quiet[i]) }
        return 10 * log10(Double(best) + 1e-3)
    }
}
