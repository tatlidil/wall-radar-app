import Foundation

/// Synthetic microphone signal for tests and for demo mode. Every value derived from it is simulated and must be
/// labelled so. Levels are plausible, not measured on an iPhone: this proves the algorithm, not the hardware range.
public final class RoomSimulator {
    public struct Mover {
        /// Metres from the phone at time t, or nil when absent.
        public var range: (Double) -> Double?
        /// Echo amplitude at 1 m, relative to the direct path.
        public var strength: Double
        /// Limb swing in metres. Zero gives a rigid reflector.
        public var limbSwing: Double
        /// Later copies of the echo that also bounced off a wall.
        public var reverberant: Bool
        public init(strength: Double = 0.05, limbSwing: Double = 0.12, reverberant: Bool = true,
                    range: @escaping (Double) -> Double?) {
            self.range = range; self.strength = strength; self.limbSwing = limbSwing; self.reverberant = reverberant
        }
    }

    public var movers: [Mover] = []
    /// Amplitude of the direct path at the microphone, full scale = 1.
    public var directLevel = 0.1
    /// Broadband noise, RMS full scale.
    public var noise = 0.0004
    /// Speech and household sound below the sonar band, RMS full scale.
    public var lowFrequencySound = 0.02
    /// Clicks with energy in the sonar band (keys, dishes): mean number per second and peak level.
    public var clicksPerSecond = 0.0
    public var clickLevel = 0.05
    /// Speaker level over time, 1 = nominal.
    public var volume: (Double) -> Double = { _ in 1 }
    /// Playback clock error against the microphone clock.
    public var clockErrorPPM = 0.0
    /// Playback glitches: from this time on the chirp is late by this many samples.
    public var playbackSlips: [(time: Double, samples: Double)] = []
    /// Phone displacement in metres. Changes every wall echo.
    public var phoneShift: (Double) -> Double = { _ in 0 }
    /// A curtain or plant moving slightly in place, in metres.
    public var curtainSwing = 0.0
    public var clipLevel = 1.0
    public private(set) var position: Int64 = 0

    private let spec: ChirpSpec
    private static let oversampling = 16
    private var chirp: [Double]
    private var walls: [(range: Double, amplitude: Double)] = []
    private var still: [Double] = []
    private var random: SplitMix
    private var low1 = 0.0, low2 = 0.0
    private var clicks: [(sample: Int64, sign: Double)] = []

    /// - Parameter speaker: what the speaker makes of each frequency, 1 = nominal.
    public init(spec: ChirpSpec, seed: UInt64 = 1, speaker: (Double) -> Double = { _ in 1 }) {
        self.spec = spec
        random = SplitMix(state: seed)
        let n = spec.period * Self.oversampling
        chirp = (0..<n).map { i in
            let at = Double(i) / Double(Self.oversampling)
            return spec.value(at: at) * speaker(spec.f0 + (spec.f1 - spec.f0) * min(at / spec.sweepSamples, 1))
        }
        // Table under the phone, furniture, walls, then a decaying diffuse tail.
        walls = [(0.12, 0.25), (0.9, 0.03), (1.7, 0.02), (2.6, 0.03), (3.9, 0.02), (5.2, 0.012)]
        for _ in 0..<50 {
            let r = 0.5 + 9 * random.uniform()
            walls.append((r, 0.012 * exp(-r / 3) * (random.uniform() * 2 - 1)))
        }
        still = [Double](repeating: 0, count: n)
        for (range, amplitude) in [(range: 0.0, amplitude: 1.0)] + walls {
            let shift = delay(range) * Double(Self.oversampling)
            for i in 0..<n { still[i] += amplitude * lookup(chirp, Double(i) - shift) }
        }
    }

    private func delay(_ range: Double) -> Double { 2 * range / Acoustics.speedOfSound * spec.sampleRate }

    /// Catmull-Rom interpolation in an oversampled periodic table; error is far below the simulated noise.
    private func lookup(_ table: [Double], _ x: Double) -> Double {
        let n = table.count
        let f = x.rounded(.down), u = x - f
        var i = Int(f) % n
        if i < 0 { i += n }
        let a = table[i == 0 ? n - 1 : i - 1], b = table[i], c = table[(i + 1) % n], d = table[(i + 2) % n]
        return b + 0.5 * u * (c - a + u * (2 * a - 5 * b + 4 * c - d + u * (3 * (b - c) + d - a)))
    }

    /// The next `count` microphone samples.
    public func render(_ count: Int) -> [Float] {
        var out = [Double](repeating: 0, count: count)
        let fs = spec.sampleRate, os = Double(Self.oversampling)
        let unknownDelay = 731.4 // The processor has to find this itself.
        let block = 48
        var start = 0
        while start < count {
            let n = min(block, count - start)
            let t0 = Double(position + Int64(start)) / fs, t1 = t0 + Double(n) / fs
            let slip = playbackSlips.reduce(0) { $1.time <= t0 ? $0 + $1.samples : $0 } + unknownDelay
            let g0 = volume(t0) * directLevel, g1 = volume(t1) * directLevel
            // Moving parts: path delay and amplitude at both ends of the block, linear in between.
            var parts: [(d0: Double, d1: Double, a: Double)] = []
            func add(_ r0: Double, _ r1: Double, _ a: Double) { parts.append((delay(r0), delay(r1), a)) }
            for m in movers {
                guard let r0 = m.range(t0), let r1 = m.range(t1) else { continue }
                let a = m.strength / max(r0 * r0, 0.05)
                add(r0, r1, a)
                if m.limbSwing > 0 {
                    for (k, share) in [0.4, 0.3].enumerated() {
                        let phase = Double(k) * 2.1 + 0.4, w = 2 * Double.pi * 1.7
                        add(r0 + 0.08 + m.limbSwing * sin(w * t0 + phase), r1 + 0.08 + m.limbSwing * sin(w * t1 + phase), a * share)
                    }
                }
                if m.reverberant { for (extra, share) in [(0.7, 0.2), (1.5, 0.12)] { add(r0 + extra, r1 + extra, a * share) } }
            }
            if curtainSwing > 0 {
                let w = 2 * Double.pi * 0.35
                add(3.3 + curtainSwing * sin(w * t0), 3.3 + curtainSwing * sin(w * t1), 0.004)
            }
            let s0 = phoneShift(t0), s1 = phoneShift(t1)
            let phoneMoved = s0 != 0 || s1 != 0
            if phoneMoved { for w in walls { add(w.range + s0, w.range + s1, w.amplitude) } }
            for i in 0..<n {
                let u = Double(i) / Double(n)
                let x = Double(position + Int64(start + i)) * (1 + clockErrorPPM * 1e-6) - slip
                var y = lookup(phoneMoved ? chirp : still, x * os)
                for p in parts { y += p.a * lookup(chirp, (x - p.d0 - (p.d1 - p.d0) * u) * os) }
                out[start + i] = y * (g0 + (g1 - g0) * u)
            }
            start += n
        }
        let first = position
        for i in 0..<count {
            // Two-pole low-pass noise: strong rumble and speech, nearly nothing at 17 kHz.
            low1 += 0.05 * (random.normal() - low1); low2 += 0.05 * (low1 - low2)
            out[i] += noise * random.normal() + lowFrequencySound * low2 * 8.7
            if clicksPerSecond > 0, random.uniform() < clicksPerSecond / fs {
                clicks.append((first + Int64(i), random.uniform() < 0.5 ? -1 : 1))
            }
        }
        if !clicks.isEmpty {
            for c in clicks {
                for k in 0..<240 {
                    let i = Int(c.sample - first) + k
                    if i >= 0 && i < count { out[i] += clickLevel * c.sign * exp(-Double(k) / 40) * sin(2.42 * Double(k)) }
                }
            }
            clicks.removeAll { $0.sample + 240 < first + Int64(count) }
        }
        position += Int64(count)
        return out.map { Float(min(max($0, -clipLevel), clipLevel)) }
    }

    /// Lets time pass without anybody recording: a buffer drop.
    public func skip(_ count: Int) { position += Int64(count) }
}

struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) * 0x1p-53 }
    mutating func normal() -> Double {
        (-2 * log(max(uniform(), 1e-300))).squareRoot() * cos(2 * .pi * uniform())
    }
}
