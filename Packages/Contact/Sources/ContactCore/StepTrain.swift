import Foundation

public enum ImpulseSource: String, Sendable, Equatable { case vibration, sound, both }

/// One short knock felt in the wall, heard through it, or both.
public struct Impulse: Sendable, Equatable, Identifiable {
    /// Seconds since boot, the clock Core Motion and audio host time share.
    public var time: Double
    public var source: ImpulseSource
    /// dB over the detection threshold, the larger of the two sensors.
    public var excess: Double
    var vibrationLevel: Double?
    var soundLevel: Double?
    public var id: Double { time }
}

public enum StrengthTrend: Sendable, Equatable { case stronger, weaker, steady }

/// Impulses that follow each other. Describes a rhythm, not who makes it.
public struct StepTrain: Sendable, Equatable {
    public var count: Int
    public var start: Double
    public var end: Double
    /// Beats per second. Nil when the spacing is not regular enough to call it a rhythm.
    public var cadence: Double?
    /// 0 = random spacing, 1 = perfectly even.
    public var regularity: Double
    /// Nil until there are enough beats to tell.
    public var trend: StrengthTrend?
    /// Impulses that both sensors caught.
    public var coincident: Int
    /// How many of the latest beats (at most twelve) the accelerometer felt.
    public var felt: Int
    /// Goes on and on without a break. Footsteps at home stop or turn; machines, clocks and taps do not.
    public var isRelentless: Bool
    /// Beats spaced more evenly than anybody walks.
    public var isTooEven: Bool
    /// Keeps the pace of a machine that was recognised a while ago.
    public var isKnownMachine = false
    /// The beats are too faint one by one; only together do they stand out. Their number is an estimate.
    public var isFaint = false
    /// The microphone gave the times of the beats, and at these times the wall moved as well.
    public var isVouched = false
    /// The beats of the latest stretch come clearly less evenly than a machine's.
    public var isUneven = false

    public var isMachineLike: Bool { isRelentless || isTooEven || isKnownMachine }
    /// The wall itself moved with the rhythm. A beat only the microphone hears may be music on this side of the wall;
    /// one felt beat may be a coincidence.
    public var isFelt: Bool { felt >= 2 || isVouched || isFaint }
}

/// Paces that turned out to be a clock or a machine. When such a rhythm drops out for a moment and comes back, it is still the
/// same machine and not somebody who walks in.
struct MachineMemory {
    static let lifetime = 600.0
    /// Nobody keeps another's pace this closely for long.
    static let closeness = 0.012
    private var known: [(period: Double, last: Double, felt: Double)] = []

    mutating func learn(_ cadence: Double, isFelt: Bool, at time: Double) {
        func isSame(_ period: Double) -> Bool { abs(period * cadence - 1) < 2 * Self.closeness }
        let felt = isFelt ? time : known.first { isSame($0.period) }?.felt ?? -.infinity
        known.removeAll { time - $0.last > Self.lifetime || isSame($0.period) }
        known.append((1 / cadence, time, felt))
        if known.count > 4 { known.removeFirst() }
    }
    /// A machine shook the wall just before, so a single knock may be one of its beats. Music that is only heard does not.
    func isNear(_ time: Double) -> Bool { known.contains { time - $0.felt < 30 } }
    /// The beat falls where a machine that shook the wall just before would have put it. Music comes back on its beat after a break,
    /// also when some beats are missed and the pace of the rest looks like another one.
    func explains(_ time: Double) -> Bool {
        known.contains { k in
            let since = (time - k.felt) / k.period
            return abs(time - k.felt) < 30 && abs(since - since.rounded()) * k.period < 0.04
        }
    }
    func explains(_ times: some Collection<Double>) -> Bool {
        times.count >= 4 && 4 * times.filter { explains($0) }.count >= 3 * times.count
    }
    /// Also when only every other beat was caught, or one between was made up.
    /// The pace of faint beats is only known to a few percent, and two a second is how people walk while a clock ticks.
    func knows(_ cadence: Double, isFaint: Bool, at time: Double) -> Bool {
        let closeness = isFaint ? 0.045 : Self.closeness, shares = isFaint ? [1.0, 2] : [0.5, 1, 2]
        return known.contains { k in
            time - k.last <= Self.lifetime && shares.contains { abs(k.period * cadence * $0 - 1) < closeness }
        }
    }
}

enum TrainAnalyzer {
    /// Longest silence inside one train. Allows one missed beat of a slow walk.
    static let longestGap = 1.7
    static let window = 12
    static let cadences = 0.7...5.5
    static let relentlessAfter = 30.0
    /// Largest spread of the beat spacing, as a share of the beat, that still counts as clockwork. Footsteps spread
    /// about 3 %; clocks and drum machines none, plus the few ms by which a beat's time is misread.
    static let clockwork = 0.012
    /// How much the time between two footsteps varies, as a share of it. Rather too little than too much.
    static let gait = 0.03

    /// The last unbroken run of impulses, or nil if there are fewer than two.
    static func latest(in impulses: [Impulse], brokenAfter blind: Double) -> StepTrain? {
        guard var first = impulses.indices.last, impulses[first].time > blind else { return nil }
        while first > 0, impulses[first].time - impulses[first - 1].time <= longestGap, impulses[first - 1].time > blind { first -= 1 }
        let run = Array(impulses[first...])
        guard run.count >= 2 else { return nil }
        let recent = Array(run.suffix(window))
        let rhythm = rhythm(of: recent.map(\.time))
        let accepted = rhythm.map { cadences.contains(1 / $0.period) && isRhythm(regularity: $0.regularity, count: recent.count) } ?? false
        let cadence = accepted ? rhythm.map { 1 / $0.period } : nil
        return StepTrain(count: run.count, start: run[0].time, end: run[run.count - 1].time,
                         cadence: cadence, regularity: rhythm?.regularity ?? 0,
                         trend: cadence == nil ? nil : trend(of: recent),
                         coincident: run.filter { $0.source == .both }.count,
                         felt: recent.filter { $0.source != .sound }.count,
                         isRelentless: cadence != nil && run[run.count - 1].time - run[0].time >= relentlessAfter,
                         isTooEven: cadence != nil && recent.count == window && spread(rhythm) < clockwork,
                         isUneven: cadence != nil && recent.count >= 8 && spread(rhythm) > 1.5 * clockwork)
    }
    private static func spread(_ r: (period: Double, regularity: Double)?) -> Double { (1 - (r?.regularity ?? 0)) * chance }

    /// A rhythm found by adding up faint beats, in the same words.
    static func train(of f: FaintRhythm, heard: [Impulse]) -> StepTrain? {
        guard f.beats.count >= 2, f.end > f.start else { return nil }
        let r = rhythm(of: Array(f.beats.suffix(window))), period = r?.period ?? (f.end - f.start) / Double(f.beats.count - 1)
        guard cadences.contains(1 / period) else { return nil }
        return StepTrain(count: f.beats.count, start: f.start, end: f.end, cadence: 1 / period, regularity: r?.regularity ?? 0, trend: nil,
                         coincident: f.beats.filter { b in heard.contains { abs($0.time - b) < ContactPipeline.coincidence } }.count,
                         felt: 0, isRelentless: f.end - f.start >= relentlessAfter, isTooEven: keepsTime(f.beats, period), isFaint: true)
    }

    /// Faint beats are timed only to about 10 ms, so single gaps say nothing about clockwork. But the small errors of feet add
    /// up: after some time a walker is far off any strict beat, a clock is not. The odd beat that is really noise must not
    /// matter, so everything here goes by medians.
    static func keepsTime(_ all: [Double], _ period: Double) -> Bool {
        let times = Array(all.suffix(32)), n = times.count
        guard n >= 12 else { return false }
        let beats = times.map { (($0 - times[0]) / period).rounded() }
        var slopes: [Double] = []
        for i in 0..<n { for j in i + 1..<n where beats[j] - beats[i] >= Double(n) / 4 { slopes.append((times[j] - times[i]) / (beats[j] - beats[i])) } }
        guard !slopes.isEmpty else { return false }
        let slope = median(slopes), rest = zip(times, beats).map { $0 - slope * $1 }, middle = median(rest)
        let off = 1.4826 * median(rest.map { abs($0 - middle) })
        let walker = (pow(gait * period, 2) * Double(n) / 15 + pow(0.01, 2)).squareRoot()
        return off < (n < 20 ? 0.35 : 0.45) * walker
    }

    /// Few beats can look even by luck, so they must be more even.
    static func isRhythm(regularity: Double, count: Int) -> Bool {
        switch count { case ..<4: false; case 4: regularity >= 0.8; case 5: regularity >= 0.7; default: regularity >= 0.55 }
    }

    static func rhythm(of times: [Double]) -> (period: Double, regularity: Double)? {
        guard var best = evenness(times) else { return nil }
        // One stray knock must not hide a clear rhythm.
        if times.count >= 6, best.regularity < 0.75 {
            for i in 1..<(times.count - 1) {
                var rest = times; rest.remove(at: i)
                if let e = evenness(rest), e.regularity > best.regularity + 0.2 { best = e }
            }
        }
        return best
    }

    static func gaps(_ times: [Double]) -> [Double] { zip(times.dropFirst(), times).map { $0 - $1 } }

    private static func evenness(_ times: [Double]) -> (period: Double, regularity: Double)? {
        guard times.count >= 3 else { return nil }
        let gaps = gaps(times)
        let typical = median(gaps)
        guard typical > 0 else { return nil }
        // A gap of about two beats is one missed beat.
        let beats = gaps.map { max(1, ($0 / typical).rounded()) }
        let missed = beats.reduce(0, +) - Double(beats.count)
        guard missed <= Double(gaps.count) / 3 else { return (typical, 0) }
        let period = zip(gaps, beats).map { $0 / $1 }.reduce(0, +) / Double(gaps.count)
        let errors = zip(gaps, beats).map { ($0 / period - $1) }
        let rms = (errors.map { $0 * $0 }.reduce(0, +) / Double(errors.count - 1)).squareRoot()
        return (period, max(0, 1 - rms / chance))
    }
    /// Unrelated impulses land anywhere in a beat: a uniform error of ±half a beat has this rms.
    private static let chance = 0.29

    /// Robust line through the strengths (Theil-Sen) plus agreement between pairs (Kendall),
    /// because single footfalls differ a lot from each other.
    static func trend(of impulses: [Impulse]) -> StrengthTrend? {
        let vibration = impulses.compactMap { i in i.vibrationLevel.map { (i.time, $0) } }
        let sound = impulses.compactMap { i in i.soundLevel.map { (i.time, $0) } }
        let track = vibration.count >= sound.count ? vibration : sound
        guard track.count >= 6 else { return nil }
        var slopes: [Double] = [], balance = 0.0
        for i in track.indices { for j in track.indices where j > i {
            slopes.append((track[j].1 - track[i].1) / (track[j].0 - track[i].0))
            balance += track[j].1 > track[i].1 ? 1 : -1
        } }
        let change = median(slopes) * (track[track.count - 1].0 - track[0].0)
        guard abs(change) >= 4, abs(balance) / Double(slopes.count) >= 0.55 else { return .steady }
        return change > 0 ? .stronger : .weaker
    }
}
