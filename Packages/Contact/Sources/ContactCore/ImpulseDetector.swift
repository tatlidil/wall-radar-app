import Foundation

/// Finds short, sharp bumps in a level track (dB) that stand out from the track's own recent quiet.
struct ImpulseDetector {
    struct Settings {
        /// Threshold above the baseline median, in robust standard deviations.
        var sigmas: Double
        /// Never trigger closer to the baseline than this, however calm the room is.
        var minimumMargin: Double
        /// Never ask for more than this. A long walk is no part of quiet, but widens its spread.
        var maximumMargin = Double.infinity
        /// A bump must rise and fall by this much.
        var prominence = 5.0
        /// Longest time within `prominence` of the peak. Hum, music and vacuum cleaners stay up longer.
        var maximumWidth: Double
        /// Longest climb to the peak. Impacts jump; voiced syllables swell.
        var maximumRise: Double
        /// One footfall can bounce (heel, then sole). Anything sooner belongs to the same footfall.
        var refractory = 0.16
        /// Quiet time needed before anything may be reported.
        var calibration = 5.0

        // Chosen on synthetic noise: about four false bumps an hour from vibration and never a false rhythm. The level is that of
        // the best match in a `VibrationBank`, whose quiet lies close together, hence the large margin in deviations.
        // Sound may err a little more often, since a lone sound does not reach the detection threshold by itself.
        static let motion = Settings(sigmas: 3.6, minimumMargin: 7.3, maximumMargin: 8, maximumWidth: 0.17, maximumRise: 0.06)
        static let sound = Settings(sigmas: 3.7, minimumMargin: 7, maximumWidth: 0.13, maximumRise: 0.045)
    }

    struct Hit { var time: Double; var level: Double; var excess: Double }

    let settings: Settings
    private(set) var baseline = RobustBaseline()
    /// Baseline median when calibration finished, to notice that the place got noisier.
    private(set) var calibratedCenter: Double?
    private var history: [(time: Double, level: Double)] = []
    private var climbing = true
    private var peak = (time: 0.0, level: -Double.infinity)
    private var valley = Double.infinity
    private var lastHit = -Double.infinity

    init(_ settings: Settings) { self.settings = settings }

    var progress: Double { min(1, Double(baseline.count) * RobustBaseline.spacing / settings.calibration) }
    var isCalibrated: Bool { calibratedCenter != nil }
    var margin: Double { min(settings.maximumMargin, max(settings.minimumMargin, settings.sigmas * baseline.spread)) }

    /// 0 = usual quiet, 1 = detection threshold.
    func relative(_ level: Double) -> Double? {
        guard baseline.center.isFinite else { return nil }
        return max(0, (level - baseline.center) / margin)
    }

    mutating func push(level: Double, at time: Double) -> Hit? {
        baseline.push(level, at: time)
        if calibratedCenter == nil, progress >= 1 { calibratedCenter = baseline.center }
        history.append((time, level))
        if history.count > 768 { history.removeFirst(256) }

        if climbing {
            if level > peak.level { peak = (time, level) }
            else if level <= peak.level - settings.prominence {
                climbing = false; valley = level
                return judge(confirmedAt: time)
            }
        } else {
            valley = min(valley, level)
            if level >= valley + settings.prominence { climbing = true; peak = (time, level) }
        }
        return nil
    }

    private mutating func judge(confirmedAt time: Double) -> Hit? {
        guard isCalibrated else { return nil }
        let excess = peak.level - (baseline.center + margin)
        guard excess > 0, peak.time - lastHit >= settings.refractory else { return nil }
        guard let start = history.last(where: { $0.time < peak.time && $0.level < peak.level - settings.prominence })?.time,
              time - start <= settings.maximumWidth, peak.time - start <= settings.maximumRise else { return nil }
        lastHit = peak.time
        return Hit(time: peak.time, level: peak.level, excess: excess)
    }

    /// The bump also stands out from the second around it. In a passing rumble every peak stands out from the usual quiet, but not
    /// from its neighbours. Ask about half a second after the bump.
    func standsOut(_ hit: (time: Double, level: Double)) -> Bool {
        let around = history.filter { abs($0.time - hit.time) <= 0.6 && abs($0.time - hit.time) > 0.12 }.map(\.level)
        return around.count < 20 || hit.level - median(around) > 0.75 * margin
    }

    /// After a hole in the data: keep what quiet looks like, forget the half-seen bump.
    mutating func interrupt() {
        history.removeAll(keepingCapacity: true)
        climbing = true; peak = (0, -.infinity); valley = .infinity
    }

    mutating func recalibrate() { self = ImpulseDetector(settings) }
}
