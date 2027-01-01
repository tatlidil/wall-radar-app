import Foundation
import simd

/// Made-up sensor data for the demo mode and the tests. Never mixed with real readings.
/// Levels are plausible guesses, not recordings of an iPhone on a wall. The noise is that of a quiet sensor; an iPhone XR was
/// measured at about 0.001 g, which is what sensitivity has to be judged at.
public struct SyntheticWall {
    public struct Thump {
        public var time: Double
        /// Peak acceleration in g and peak sound in full scale.
        public var vibration: Double
        public var sound: Double
        public init(time: Double, vibration: Double = 0.006, sound: Double = 0.02) { self.time = time; self.vibration = vibration; self.sound = sound }
    }
    public var thumps: [Thump] = []
    /// Per axis, g rms, and microphone rms in full scale.
    public var vibrationNoise = 0.0004
    public var soundNoise = 0.0008
    /// Pitch at which this wall rings after a step, Hz, and the direction it moves in.
    public var ring = 27.0
    public var direction = SIMD3(0.35, 0.3, 0.88)
    public static let motionRate = 100.0
    public static let soundRate = 16_000.0
    private var random: SplitMix
    private var brown = 0.0

    public init(seed: UInt64) { random = SplitMix(state: seed) }

    public mutating func steps(from start: Double, count: Int, cadence: Double, jitter: Double = 0.03,
                               vibration: Double = 0.006, sound: Double = 0.02, dBPerStep: Double = 0, variation: Double = 1.5) {
        var t = start
        for i in 0..<count {
            let gain = pow(10, (dBPerStep * Double(i) + variation * gaussian()) / 20)
            thumps.append(Thump(time: t, vibration: vibration * gain, sound: sound * gain))
            t += (1 + jitter * gaussian()) / cadence
        }
    }

    public mutating func motion(at t: Double) -> (acceleration: SIMD3<Double>, rotation: SIMD3<Double>) {
        var a = SIMD3(0, -0.98, -0.2)
        for th in thumps where t >= th.time && t - th.time < 0.4 {
            let s = t - th.time
            let v = th.vibration * exp(-s / 0.04) * sin(2 * .pi * ring * s + 0.6)
            a += direction * v
        }
        let r = SIMD3(gaussian(), gaussian(), gaussian()) * 0.003
        return (a + SIMD3(gaussian(), gaussian(), gaussian()) * vibrationNoise, r)
    }

    public mutating func sound(from start: Double, count: Int) -> [Float] {
        let near = thumps.filter { $0.time > start - 0.5 && $0.time < start + Double(count) / Self.soundRate }
        return (0..<count).map { i in
            let t = start + Double(i) / Self.soundRate
            // Room noise falls with frequency; add white hiss and mains hum.
            brown = 0.98 * brown + 0.2 * gaussian()
            var v = soundNoise * (0.9 * brown + 0.3 * gaussian() + 0.4 * sin(2 * .pi * 50 * t))
            for th in near where t >= th.time {
                let s = t - th.time
                v += th.sound * exp(-s / 0.045) * (sin(2 * .pi * 65 * s) + 0.5 * sin(2 * .pi * 140 * s)) / 1.5
            }
            return Float(v)
        }
    }

    public mutating func gaussian() -> Double {
        let u = max(Double.leastNormalMagnitude, Double.random(in: 0..<1, using: &random))
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * Double.random(in: 0..<1, using: &random))
    }

    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}
