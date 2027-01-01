import Foundation

/// Beats that are too faint one by one but stand out together, because they come at a walking pace.
public struct FaintRhythm: Sendable, Equatable {
    /// Estimated times of the beats, seconds since boot, oldest first.
    public var beats: [Double]
    /// Decimal logarithm of how much better steps explain the last seconds than plain noise does.
    public var score: Double
    public var start: Double { beats.first ?? 0 }
    public var end: Double { beats.last ?? 0 }
}

/// Weighs two explanations against each other, for every channel of a `VibrationBank` and every walking pace: somebody walks
/// here, or this is noise. Each beat multiplies the odds by how well it fits a step, and the next one may come a little early or
/// late, as feet do. Beats that prove nothing alone add up this way, and noise is unlikely to be mistaken for a walk by
/// construction: its odds stay near one on average, however long it lasts.
struct RhythmFinder {
    /// Seconds. All work happens in steps of this length.
    static let bin = 0.02
    /// Strength of the steps it looks for, as energy over the usual noise. Stronger and somewhat weaker ones are found too.
    static let strength: Float = 5
    /// One beat counts no more than this, however strong. A slammed door is one beat, not a walk.
    static let strongest: Float = 12
    /// From here on a beat counts as really there, as energy over what is usual. Noise reaches it once in thirty times.
    static let present = 3.5
    /// The strongest step of a walk has no more than this many times the energy of the others.
    static let unevenness = 10.0
    /// The odds that a walk goes on for another beat.
    static let memory: Float = 0.93
    /// Spread of the time between steps, as a share of it.
    static let looseness = 0.045
    /// Seconds between two beats, from running to a slow walk.
    static let periods: [Double] = (0..<12).map { 0.32 * pow(1.11, Double($0)) }
    /// Limits for `score`, found by running simulated quiet for hundreds of hours.
    static let hint = 6.3
    static let certain = 8.6
    /// The same scale, for beats whose times the microphone already gave. Little is left to chance then, so less is enough.
    static let vouched = 4.5

    private static let longBins = 2048
    /// Bins on each side that tell how loud it is around a possible beat, without the beat itself.
    private static let near = 5, far = 15
    /// Per pace: how likely the beat before lies that many bins back.
    private let steps: [(first: Int, weights: [Float])]
    private let channels: Int
    private var energy: [Float]
    /// Odds that a beat falls on this bin and all before it fit: [pace][bin][channel].
    private var odds: [Float]
    /// Energy over what is usual there and then, and over the usual quiet alone: [bin][channel].
    private var value: [Float]
    private var loudness: [Float]
    private var newest: Int?
    private var filled = 0
    private var best: (score: Float, pace: Int, at: Int)?
    private(set) var rhythm: FaintRhythm?
    private var quiet: [Float] = []
    private var chance: [Float]

    init(channels: Int) {
        self.channels = channels
        steps = Self.periods.map { p in
            let spread = max(p * Self.looseness, 0.6 * Self.bin), reach = 2.2 * spread
            let lags = Int(((p - reach) / Self.bin).rounded())...Int(((p + reach) / Self.bin).rounded())
            let w = lags.map { exp(-pow((Double($0) * Self.bin - p) / spread, 2) / 2) }, all = w.reduce(0, +)
            return (lags.lowerBound, w.map { Float($0 / all) * Self.memory })
        }
        energy = Array(repeating: 0, count: channels * 64)
        value = Array(repeating: 0, count: channels * Self.longBins)
        loudness = value
        odds = Array(repeating: 0, count: channels * steps.count * Self.longBins)
        chance = Array(repeating: 0, count: channels)
    }

    /// After a hole in the data or a hand on the phone.
    mutating func restart() {
        newest = nil; filled = 0; best = nil; rhythm = nil
        for i in odds.indices { odds[i] = 0 }
        for i in value.indices { value[i] = 0 }
    }

    /// - Parameter time: of the energies in `bank`, its lag already taken off.
    mutating func push(_ bank: VibrationBank, at time: Double) {
        let now = Int((time / Self.bin).rounded(.down))
        if let last = newest {
            guard now > last else { return }
            // A few missing samples: the last value holds.
            if now - last < 20 { for b in last + 1..<now { store(bank, b); step(b - Self.far) } }
        }
        newest = now
        store(bank, now)
        step(now - Self.far)
    }

    private mutating func store(_ bank: VibrationBank, _ b: Int) {
        for c in 0..<channels { energy[(b & 63) * channels + c] = bank.energy[c] }
        quiet = bank.quiet
        filled += 1
    }

    private mutating func step(_ b: Int) {
        guard filled > 2 * Self.far else { return }
        let long = Self.longBins, n = channels, cap = Self.strongest
        let gain = Self.strength / (1 + Self.strength), base = 1 / (1 + Self.strength)
        let sides = Float(2 * (Self.far - Self.near + 1))
        energy.withUnsafeBufferPointer { energy in value.withUnsafeMutableBufferPointer { value in
        loudness.withUnsafeMutableBufferPointer { loudness in chance.withUnsafeMutableBufferPointer { chance in
            for c in 0..<n { chance[c] = 0 }
            for d in Self.near...Self.far {
                let l = energy.baseAddress! + ((b - d) & 63) * n, r = energy.baseAddress! + ((b + d) & 63) * n
                for c in 0..<n { chance[c] += l[c] + r[c] }
            }
            let here = energy.baseAddress! + (b & 63) * n, out = value.baseAddress! + (b & (long - 1)) * n
            let loud = loudness.baseAddress! + (b & (long - 1)) * n
            for c in 0..<n {
                // Against the usual quiet, or against the moment itself when that is louder: a passing lorry has no beats.
                let v = here[c] / max(quiet[c], chance[c] / sides, 1e-14)
                out[c] = v
                loud[c] = here[c] / max(quiet[c], 1e-14)
                chance[c] = base * expf(gain * min(v, cap))
            }
        } } } }
        var top: (score: Float, pace: Int) = (0, 0)
        odds.withUnsafeMutableBufferPointer { odds in chance.withUnsafeBufferPointer { chance in
            for (p, step) in steps.enumerated() {
                let block = odds.baseAddress! + p * long * n, out = block + (b & (long - 1)) * n
                for c in 0..<n { out[c] = 1 }
                for (i, w) in step.weights.enumerated() {
                    let past = block + ((b - step.first - i) & (long - 1)) * n
                    for c in 0..<n { out[c] += w * past[c] }
                }
                var all: Float = 0
                for c in 0..<n { out[c] = min(out[c] * chance[c], 1e30); all += out[c] }
                if all > top.score { top = (all, p) }
            }
        } }
        consider(log10f(max(top.score / Float(n * steps.count), 1e-20)), top.pace, b)
    }

    private mutating func consider(_ score: Float, _ pace: Int, _ b: Int) {
        guard score >= Float(Self.hint) else { return }
        // Between two beats the odds of a clear rhythm still pass the limit. Only the beats themselves count.
        if let best, b - best.at < Int(1.2 * Self.periods[best.pace] / Self.bin), score < best.score { return }
        guard let r = trace(pace, b, score), r.end > (rhythm?.end ?? 0) - 0.1 else { return }
        best = (score, pace, b)
        rhythm = r
    }

    /// How much better steps explain the vibration at these moments than noise does, as a decimal logarithm. For beats that the
    /// microphone heard: the wall may answer a little earlier or later than the air, but by the same time for all of them.
    func score(at times: [Double]) -> Double {
        guard let newest, !times.isEmpty else { return 0 }
        let bins = times.map { Int(($0 / Self.bin).rounded(.down)) }
        guard let first = bins.min(), let last = bins.max(), newest - first < Self.longBins - 32, last + 4 <= newest - Self.far else { return 0 }
        let gain = Self.strength / (1 + Self.strength), base = -log(1 + Self.strength)
        var sum = 0.0
        for shift in -4...4 {
            for c in 0..<channels {
                var fit: Float = 0
                for b in bins { fit += base + gain * min(value[((b + shift) & (Self.longBins - 1)) * channels + c], Self.strongest) }
                sum += exp(Double(fit))
            }
        }
        return log10(max(sum / Double(9 * channels), 1e-20))
    }

    /// The most likely beats that lead up to bin `end`.
    private func trace(_ pace: Int, _ end: Int, _ score: Float) -> FaintRhythm? {
        let long = Self.longBins, block = pace * long * channels, step = steps[pace]
        func at(_ b: Int, _ c: Int) -> Float { odds[block + (b & (long - 1)) * channels + c] }
        let c = (0..<channels).max { at(end, $0) < at(end, $1) }!
        var bins = [end], b = end
        while end - b < long - 128 {
            var back = 0, most: Float = 1
            for (i, w) in step.weights.enumerated() {
                let o = w * at(b - step.first - i, c)
                if o > most { most = o; back = step.first + i }
            }
            guard back > 0 else { break }
            b -= back; bins.append(b)
        }
        bins.reverse()
        func match(_ b: Int) -> Double { Double(value[(b & (long - 1)) * channels + c]) }
        var values = bins.map(match)
        // The walk lasts from where the evidence begins to grow to where it stops growing. Without a toll for every beat the
        // best path would wander on through the noise.
        let gain = Double(Self.strength / (1 + Self.strength)), base = -log(1 + Double(Self.strength)) - 2.0
        var sum = 0.0, low = (sum: 0.0, at: 0), run = (gain: -Double.infinity, first: 0, last: 0)
        for (i, v) in values.enumerated() {
            sum += base + gain * min(v, Double(Self.strongest))
            if sum - low.sum > run.gain { run = (sum - low.sum, low.at, i) }
            if sum < low.sum { low = (sum, i + 1) }
        }
        guard run.last > run.first else { return nil }
        bins = Array(bins[run.first...run.last]); values = Array(values[run.first...run.last])
        // Judged by the channel that shows each beat best, since a strong walk is found in every other one too.
        var loud = bins.map { b in
            let i = (b & (long - 1)) * channels
            return Double(loudness[i..<i + channels].max() ?? 0)
        }
        // Steps of one walk are of the same kind. When somebody stops, noise is no step that suddenly became faint.
        let usual = median(loud)
        while let l = loud.last, l * Self.unevenness < usual { loud.removeLast(); bins.removeLast(); values.removeLast() }
        // Six of the latest ten beats must be there, and like the strongest. A lorry has three axles and somebody knocks three
        // times; chance adds the odd beat between them.
        let strongest = loud.suffix(12).max() ?? 0
        guard zip(values, loud).suffix(10).filter({ $0 > Self.present && $1 * Self.unevenness >= strongest }).count >= 6 else { return nil }
        let beats = bins.map { b -> Double in
            // Peak of the parabola through three bins, for times finer than a bin.
            let l = match(b - 1), m = match(b), r = match(b + 1), curve = 2 * m - l - r
            return (Double(b) + 0.5 + (curve > 0 ? min(max((r - l) / (2 * curve), -0.5), 0.5) : 0)) * Self.bin
        }
        return FaintRhythm(beats: beats, score: Double(score))
    }
}
