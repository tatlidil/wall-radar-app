import Foundation

/// What a quiet link looks like.
///
/// Advertisements hop over channels 37/38/39 and CoreBluetooth does not say which one a packet used. Multipath gives each
/// channel its own strength, so even in an empty room the RSSI jumps between up to three levels. A plain windowed variance
/// would read those jumps as disturbance (or hide a real one under them). Here the quiet recording is modelled as one to
/// three levels with a common spread. How often each level turns up is learned but never held against a window: the phone's
/// scan timing changes that without anybody moving.
public struct LevelModel: Sendable, Equatable {
    public var levels: [Double]
    public var weights: [Double]
    public var sigma: Double

    public func nearest(_ x: Double) -> Int {
        var best = 0
        for i in levels.indices where abs(x - levels[i]) < abs(x - levels[best]) { best = i }
        return best
    }

    public func squaredDeviation(_ x: Double, cap: Double) -> Double {
        let d = (x - levels[nearest(x)]) / sigma
        return min(d * d, cap)
    }

    /// EM on the integer histogram, with a small flat component that soaks up corrupted packets. The number of levels is
    /// chosen by BIC.
    static func fit(_ values: [Double], maxLevels: Int, minSigma: Double) -> LevelModel? {
        guard values.count >= 10 else { return nil }
        let sorted = values.sorted()
        func q(_ p: Double) -> Double { sorted[min(max(Int(p * Double(sorted.count - 1) + 0.5), 0), sorted.count - 1)] }
        let bins = Dictionary(grouping: values) { $0 }.map { (x: $0.key, n: Double($0.value.count)) }.sorted { $0.x < $1.x }
        let n = Double(values.count), flat = 0.02 / 60
        var best: (bic: Double, model: LevelModel)?
        for k in 1...max(1, maxLevels) {
            let byRank = (0..<k).map { q((Double($0) + 0.5) / Double(k)) }
            let lo = q(0.03), hi = q(0.97)
            let bySpan = (0..<k).map { k == 1 ? q(0.5) : lo + (hi - lo) * Double($0) / Double(k - 1) }
            for start in [byRank, bySpan] {
                var mu = start, w = [Double](repeating: 0.98 / Double(k), count: k), sigma = 1.2, logL = 0.0
                for _ in 0..<60 {
                    var sw = [Double](repeating: 0, count: k), sx = sw, sv = 0.0
                    logL = 0
                    for b in bins {
                        let p = (0..<k).map { w[$0] * exp(-pow((b.x - mu[$0]) / sigma, 2) / 2) / (sigma * 2.5066) }
                        let total = p.reduce(flat, +)
                        logL += b.n * log(total)
                        for j in 0..<k {
                            let r = b.n * p[j] / total
                            sw[j] += r; sx[j] += r * b.x; sv += r * (b.x - mu[j]) * (b.x - mu[j])
                        }
                    }
                    let sum = max(sw.reduce(0, +), 1e-9)
                    for j in 0..<k { if sw[j] > 1e-6 { mu[j] = sx[j] / sw[j] }; w[j] = 0.98 * sw[j] / sum }
                    sigma = max((sv / sum).squareRoot(), 0.6)
                }
                let bic = -2 * logL + Double(2 * k) * log(n)
                if bic < (best?.bic ?? .infinity) {
                    let order = mu.indices.sorted { mu[$0] < mu[$1] }.filter { w[$0] > 0.04 }
                    guard !order.isEmpty else { continue }
                    best = (bic, LevelModel(levels: order.map { mu[$0] }, weights: order.map { w[$0] }, sigma: max(sigma, minSigma)))
                }
            }
        }
        return best?.model
    }
}

/// Compares "quiet" with "every level shifted by the same amount and spread wider for most of the window".
///
/// The channel of a packet is unknown, so a shadow that lowers all channels can put one of them exactly on another one's
/// quiet level. Judging each sample alone misses that; judging the window's whole mixture does not. A single corrupted
/// packet does not score either, because the ordinary samples beside it speak against a wider or shifted mixture.
struct ShiftTest {
    private static let lowest = -110, count = 110
    private static let shifts = (-10...10).map(Double.init), widths = [1.0, 2.0, 3.5]
    /// Part of the window assumed disturbed: a crossing lasts 2 to 3 of the 4 seconds.
    private static let share = 0.7
    /// Corrupted packets, spread evenly over 60 dB.
    private static let flat = 0.04 / 60
    /// Receivers wander by a fraction of a dB for seconds at a time. A shift this small is still "quiet": it is
    /// allowed on the quiet side of the comparison instead of being reported as a tiny but certain change. Two channels less
    /// than about two sigmas apart are learned as one level, and that level moves when the phone hears the other one
    /// more often, so the allowance grows with sigma.
    private static let tolerated = [-1.0, -0.5, 0.5, 1.0]
    private static let toleratedSigmas = 1.5
    /// Log ratio of all 62 combinations against the learned quiet mixture, for each whole dBm.
    private var changed: [SIMD64<Float>] = []
    /// For each quiet shift (none, then the tolerated ones), level and whole dBm: that level's share of the density,
    /// relative to the learned quiet mixture. The weights are left out, they are fitted per window.
    private var calm: [[[Double]]] = []
    private let weights: [Double]

    init(_ m: LevelModel) {
        let total = m.weights.reduce(0, +)
        weights = m.weights.map { $0 / total }
        func bell(_ x: Double, _ level: Double, _ sigma: Double) -> Double {
            0.96 * exp(-pow((x - level) / sigma, 2) / 2) / (sigma * 2.5066)
        }
        func density(_ x: Double, _ shift: Double, _ sigma: Double) -> Double {
            zip(m.levels, weights).reduce(Self.flat) { $0 + $1.1 * bell(x, $1.0 + shift, sigma) }
        }
        let xs = (0..<Self.count).map { Double($0 + Self.lowest) }, quiet = xs.map { density($0, 0, m.sigma) }
        let combos = Self.widths.flatMap { w in Self.shifts.filter { w > 1 || $0 != 0 }.map { (shift: $0, width: w) } }
        for (x, q) in zip(xs, quiet) {
            var row = SIMD64<Float>(repeating: -1e6)
            for (i, c) in combos.enumerated() {
                row[i] = Float(log(1 - Self.share + Self.share * density(x, c.shift, c.width * m.sigma) / q))
            }
            changed.append(row)
        }
        let allowance = max(1, Self.toleratedSigmas * m.sigma)
        calm = ([0] + Self.tolerated.map { $0 * allowance }).map { s in
            m.levels.map { level in zip(xs, quiet).map { (Self.flat + bell($0, level + s, m.sigma)) / $1 } }
        }
    }

    /// Largest log likelihood ratio against the best quiet explanation, never negative.
    ///
    /// How often each channel is heard is up to the phone's scan, so the quiet side may choose the weights that suit the
    /// window best. Hearing the known levels in other proportions therefore never scores.
    func ratio(_ values: ArraySlice<Double>) -> Double {
        let bins = values.map { min(max(Int($0) - Self.lowest, 0), Self.count - 1) }
        var a = SIMD64<Float>()
        for i in bins { a += changed[i] }
        let best = Double(a.max())
        guard best > 0 else { return 0 }
        var quiet = 0.0
        for levels in calm {
            quiet = max(quiet, bestWeights(levels, bins))
            if quiet >= best { return 0 }
        }
        return best - quiet
    }

    /// Log likelihood of the window with the best weights, by EM (the problem has a single maximum).
    private func bestWeights(_ levels: [[Double]], _ bins: [Int]) -> Double {
        var w = weights, logL = -Double.infinity
        for _ in 0..<(levels.count > 1 ? 12 : 1) {
            var next = [Double](repeating: 0, count: w.count), sum = 0.0
            for i in bins {
                var p = 0.0
                for j in 0..<w.count { p += w[j] * levels[j][i] }
                sum += log(p)
                for j in 0..<w.count { next[j] += w[j] * levels[j][i] / p }
            }
            let gain = sum - logL
            logL = sum
            if gain < 0.01 { break }
            for j in 0..<w.count { w[j] = max(next[j] / Double(bins.count), 1e-3) }
        }
        return logL
    }
}

/// A steady level that is not the calibrated one.
struct SettledLevel {
    let test: ShiftTest
    let since: TimeInterval
    let fitted: TimeInterval
    init(model: LevelModel, since: TimeInterval, fitted: TimeInterval) { test = ShiftTest(model); self.since = since; self.fitted = fitted }
}

/// A calibrated link.
struct LinkBaseline {
    var model: LevelModel
    /// Levels as calibrated; `model.levels` may follow slow drift away from these.
    let origin: [Double]
    let rate: Double
    let median: Double
    let totalVariance: Double
    let wander: Double
    /// The quiet recording in time order.
    private let quiet: [Double]
    private var inflation: [Int: Double] = [:]
    private var test: ShiftTest
    private var tested: [Double]

    init(model: LevelModel, samples: [RadioSample], duration: TimeInterval) {
        self.model = model
        origin = model.levels
        rate = Double(samples.count) / duration
        let values = samples.map(\.rssi)
        median = Stats.median(values)
        totalVariance = Stats.variance(values)
        wander = Stats.wander(samples, length: 1)
        quiet = values
        test = ShiftTest(model)
        tested = model.levels
    }

    /// How surprising a window is, as a z score. Twice the log likelihood ratio with two free numbers (shift, width)
    /// follows chi-square with two degrees of freedom, whose tail is simply exp(-ratio). Noise that is correlated in time
    /// (including the order in which the phone scans channels) makes the ratio larger even in quiet; sliding windows of
    /// the real quiet recording show by how much, and the ratio is divided by that. The free weights and shifts of the quiet
    /// side make it smaller; that is given back only in part, because a minute holds few windows to judge it by.
    /// `other` puts another level in the place of the calibrated one; the noise stays that of this link.
    mutating func z(_ values: [Double], against other: ShiftTest? = nil) -> Double {
        let n = values.count
        if inflation[n] == nil {
            var f = 1.0
            if quiet.count >= 2 * n {
                let calm = ShiftTest(LevelModel(levels: origin, weights: model.weights, sigma: model.sigma))
                f = max(0.75, Stats.mean(stride(from: 0, through: quiet.count - n, by: max(n / 4, 1)).map { calm.ratio(quiet[$0..<($0 + n)]) }))
            }
            inflation[n] = f
        }
        if zip(tested, model.levels).contains(where: { abs($0 - $1) > 0.05 }) { test = ShiftTest(model); tested = model.levels }
        // A ratio of 0 only says "not above the middle"; -0.8 is the average of the lower half of a standard normal.
        return max(Stats.zScore(upperTail: exp(-(other ?? test).ratio(values[...]) / inflation[n]!)), -0.8)
    }

    /// Usefulness 0...1: how often it is heard, how steady it is, how far above the noise floor it is. Geometric mean, so
    /// one bad property cannot be bought off with two good ones.
    var score: Double { LinkBaseline.score(rate: rate, sigma: model.sigma, median: median) }

    static func score(rate: Double, sigma: Double, median: Double) -> Double {
        let r = min(max(rate / 4, 0.02), 1)
        let s = min(1.0 / max(sigma, 0.5), 1)
        // Under about -90 dBm packets start to disappear. A device touching the phone has no path to disturb.
        let l = median > -35 ? 0.4 : min(max((median + 98) / 23, 0.02), 1)
        return cbrt(r * s * l)
    }
}

/// Decides whether a recording is usable as "quiet".
enum QuietCheck {
    /// `late`: heard often enough, but not for most of the recording. It needs more time.
    enum Verdict { case good(LinkBaseline), notHeard, sparse, late, unstable }

    static func assess(_ s: [RadioSample], duration: TimeInterval, now: TimeInterval, config c: RadioConfig) -> Verdict {
        guard s.count >= 3, let t0 = s.first?.time, let t1 = s.last?.time else { return .notHeard }
        guard Double(s.count) / duration >= c.minRate, t1 - t0 > duration * 0.75 else {
            let heard = max(now - t0, 5)
            return heard < duration * 0.8 && Double(s.count) / heard >= c.minRate ? .late : .sparse
        }
        guard var model = LevelModel.fit(s.map(\.rssi), maxLevels: c.maxLevels, minSigma: c.minSigma) else { return .sparse }
        guard model.sigma <= c.maxQuietSigma else { return .unstable }

        // A channel level keeps coming back through the whole recording; a passing person makes a level only once.
        let blocks = 6
        func block(_ t: TimeInterval) -> Int { min(Int((t - t0) / (t1 - t0) * Double(blocks)), blocks - 1) }
        var seen = [Set<Int>](repeating: [], count: model.levels.count)
        for x in s { seen[model.nearest(x.rssi)].insert(block(x.time)) }
        let keep = model.levels.indices.filter { seen[$0].count >= blocks / 2 + 1 }
        guard !keep.isEmpty else { return .unstable }
        model.levels = keep.map { model.levels[$0] }
        model.weights = keep.map { model.weights[$0] }

        // The level around the learned levels must not walk during the recording.
        var residuals = [[Double]](repeating: [], count: blocks)
        for x in s { residuals[block(x.time)].append(x.rssi - model.levels[model.nearest(x.rssi)]) }
        let means = residuals.filter { $0.count >= 3 }.map(Stats.mean)
        guard Stats.variance(means) < 1.0 else { return .unstable }

        // No window inside the recording may itself look like an event. The spread used here comes from the calmer half
        // of the windows, so an event cannot excuse itself.
        let e = s.map { model.squaredDeviation($0.rssi, cap: c.squaredCap) }
        let rate = Double(s.count) / duration
        let n = max(c.minSamples, Int(rate * c.window))
        if e.count >= 3 * n {
            let t = (0...(e.count - n)).map { Stats.trimmedMean(e[$0..<($0 + n)]) }
            let typical = max(Stats.median(t), 0.5)
            let worst = Stats.gammaZ(t.max() ?? 0, mean: typical, variance: 2.6 * typical * typical / Double(n))
            if worst > 4.5 { return .unstable }
        }
        return .good(LinkBaseline(model: model, samples: s, duration: duration))
    }
}
