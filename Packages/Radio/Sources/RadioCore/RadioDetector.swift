import Foundation

/// State of one of the user's own devices.
public enum LinkStatus: String, Sendable, Equatable {
    /// Quiet recording still running.
    case learning
    /// Counts towards the reading.
    case active
    /// Heard, but too few packets in the current window.
    case thin
    /// Not heard any more. Excluded; its silence is not treated as movement.
    case missing
    /// Never heard during calibration.
    case notHeard
    /// Too few packets for a short event.
    case sparse
    /// Would not stay still during calibration (carried around, or somebody walked).
    case unstable
    /// Took a new identifier. Counts again once it has matched its old quiet recording for a while.
    case checking
    /// Settled on a new steady level: device or furniture moved. Excluded until it returns or is calibrated again.
    case shifted
}

public struct LinkReading: Sendable, Identifiable, Equatable {
    public var id: UUID
    public var status: LinkStatus
    /// Disturbance on the scale of `Evidence.motion` (0.5 = threshold); nil when nothing was measured in this window.
    public var disturbance: Double?
    public var z: Double?
    public var lastRSSI: Int?
    public var lastHeard: TimeInterval?
    /// Packets per second in the quiet recording.
    public var rate: Double?
    /// Usefulness 0...1.
    public var score: Double?
    /// Quiet levels found, dBm.
    public var levels: [Double]
    /// Steady, but not on the level of the quiet recording: something now stands differently. `disturbance` is then
    /// measured against the new level.
    public var levelChanged = false
}

/// Why the quiet minute does not come to an end.
public enum LearnProblem: String, Sendable, Equatable {
    /// Everything that is heard sends too rarely to notice somebody walking by. Waiting longer changes nothing.
    case sparse
    /// Heard often enough, but never steady for a whole minute.
    case unstable
}

public enum RadioPhase: Sendable, Equatable {
    case noEmitters
    case phoneMoving
    /// Nothing tells whether the phone lies still, so a carried phone would look like movement. Not measuring.
    case phoneUnknown
    case settling
    /// `disturbed`: the minute is over, but the signals have not been quiet for a whole minute yet.
    case calibrating(progress: Double, disturbed: Bool)
    /// Learning did not work. It goes on trying, but the user should change something.
    case cannotLearn(LearnProblem)
    case verifying
    case noSignal
    /// Many packets are being lost on most links at once: busy 2.4 GHz band. Movement would be missed, so nothing is said.
    case interference
    case running
    /// Learned and running, but for some time now none of the devices could be used. Set by `RadioPipeline`.
    case nothingUsable
}

public struct RadioReading: Sendable, Equatable {
    public var phase: RadioPhase
    public var links: [LinkReading]
    public var detected = false
    /// 0...1, 0.5 = threshold. Reaches 0.5 only when the time rule also agrees.
    public var motion = 0.0
    public var confidence = 0.0
    public var fusedZ = 0.0
    public var linksUsed = 0
    /// Most disturbed link while `detected`; the movement is near the path from the phone to this device.
    public var strongest: UUID?
    public var interference: Bool { phase == .interference }
    /// The link that settled furthest from its quiet level, while nothing moves near it.
    public var changed: UUID?
    /// Seconds since the current detection began.
    public var detectedFor: TimeInterval = 0
}

/// One minute of calibration holds only about 15 separate windows, too few to know how often a link's z score runs high by
/// itself. This keeps measuring it while the home is calm and scales noisy links down. It never scales up.
struct CalmNoise {
    /// Starts as if 25 ideal windows had been seen. Only the upper half matters (the lower one is cut off by the test),
    /// and it holds half of a standard normal's mean square of 1.
    private var n = 25.0, squares = 12.5
    private var pending: [(t: TimeInterval, z: Double)] = []
    private var last: TimeInterval = -.infinity

    var scale: Double { min(max((2 * squares / n).squareRoot(), 1), 2) }
    /// One value per window length, so consecutive values do not share samples.
    mutating func note(_ z: Double, now: TimeInterval, every: TimeInterval) {
        guard now - last >= every else { return }
        last = now
        pending.append((now, min(max(z, 0), 6)))
    }
    /// Values older than `limit` become part of the noise record.
    mutating func accept(until limit: TimeInterval) {
        while let p = pending.first, p.t <= limit {
            pending.removeFirst()
            // Forget over about 400 windows (half an hour).
            let keep = n > 400 ? 1 - 1 / 400.0 : 1
            n = n * keep + 1; squares = squares * keep + p.z * p.z
        }
    }
    mutating func discard(until limit: TimeInterval) { pending.removeAll { $0.t <= limit } }
}

/// Turns advertisement RSSI from several fixed devices into one "something moved" reading.
///
/// Per link: a likelihood ratio test of a short window against the link's own learned quiet levels, as a z score. This follows the quiet-profile idea of RASID (Kosba et al., arXiv 1105.6084) and the
/// quiet versus short-term variance rule for BLE by Brockmann et al. (EWSN 2018).
///
/// Fusion: a person far from most paths disturbs one link, a person near the phone disturbs all. So two tests run side by
/// side: weighted Stouffer (sum of z, with an allowance for correlated noise) and Bonferroni on the strongest link. The
/// smaller p value counts twice, which keeps the combination valid whichever of the two wins.
///
/// Not thread safe; use it from one queue. Time is any monotonic clock in seconds.
public final class RadioDetector {
    public let config: RadioConfig

    private final class Link {
        var id: UUID
        var samples: [RadioSample] = []
        var baseline: LinkBaseline?
        var status: LinkStatus = .learning
        var z: Double?
        var lastRSSI: Int?
        var lastHeard: TimeInterval?
        var disturbedSince: TimeInterval?
        var calmSince: TimeInterval?
        var driftCursor: TimeInterval = -.infinity
        var noise = CalmNoise()
        /// The steady level a changed path has settled on, a stand-in until it returns or is taken out.
        var settled: SettledLevel?
        var nextFit: TimeInterval = -.infinity
        /// The window has disagreed with `settled` since then.
        var leftSince: TimeInterval?
        /// Steady on `settled` right now, and when that was last so.
        var levelChanged = false
        var changedAt: TimeInterval = -.infinity
        /// Window of the last evaluation and its z, so an unchanged window is not computed twice.
        var evaluated: (first: TimeInterval, last: TimeInterval, count: Int, z: Double)?
        init(_ id: UUID) { self.id = id }
    }

    private enum Mode { case idle, calibrating(since: TimeInterval), verifying(since: TimeInterval), running }

    private var links: [Link] = []
    private var mode = Mode.idle
    private var still: Bool? = true
    private var stillSince: TimeInterval = -.infinity
    private var calibratedAt: TimeInterval = 0
    private var nextCheck: TimeInterval = 0
    private var aboveSince: TimeInterval?
    private var belowSince: TimeInterval?
    private var detectedSince: TimeInterval?
    private var lastDisturbed: TimeInterval = -.infinity
    private var resumedAt: TimeInterval = -.infinity
    private var blindUntil: TimeInterval = -.infinity
    private var losingSince: TimeInterval?
    private var learnProblem: RadioPhase?

    public init(config: RadioConfig = .init()) { self.config = config }

    // MARK: Input

    /// The user's own devices. While others are being measured, a new one is learned beside them.
    public func setEmitters(_ ids: [UUID]) {
        let old = Dictionary(uniqueKeysWithValues: links.map { ($0.id, $0) })
        links = ids.map { old[$0] ?? Link($0) }
        if ids.contains(where: { old[$0] == nil }), !links.contains(where: { $0.baseline != nil }) { recalibrate() }
    }

    /// The same device under a new identifier. It has not been moved, so its quiet recording is tried before a new one is made.
    public func replace(_ old: UUID, with new: UUID, time: TimeInterval) {
        guard let l = links.first(where: { $0.id == old }), !links.contains(where: { $0.id == new }) else { return }
        l.id = new; l.lastHeard = time
        guard l.baseline != nil else {
            if learnProblem != nil { recalibrate() }
            return
        }
        l.status = .checking; l.z = nil; l.evaluated = nil
        l.samples.removeAll()
        forget(l)
    }

    public func recalibrate() {
        mode = .idle; learnProblem = nil
        for l in links { l.baseline = nil; l.status = .learning }
        clearWindows()
    }

    public func ingest(id: UUID, rssi: Int, time: TimeInterval) {
        guard RadioSample.isValid(rssi), let l = links.first(where: { $0.id == id }) else { return }
        l.lastRSSI = rssi
        l.lastHeard = max(l.lastHeard ?? time, time)
        guard still == true else { return }
        if let last = l.samples.last, time < last.time { return }
        l.samples.append(RadioSample(time: time, rssi: Double(rssi)))
    }

    /// From `StillnessGate`. A moved phone changes every path at once, so nothing measured before counts as current.
    /// Nil when nobody can tell; that is never taken for "still".
    public func phone(still now: Bool?, time: TimeInterval) {
        guard now != still else { return }
        still = now
        if now == true { stillSince = time }
        interrupted()
    }

    /// The stream stopped and came back (background, Bluetooth off). The phone may have been moved unseen.
    public func interrupted() {
        clearWindows()
        switch mode {
        case .idle: break
        case .calibrating: mode = .idle
        case .verifying, .running: mode = .verifying(since: .nan)
        }
    }

    private func clearWindows() {
        for l in links { l.samples.removeAll(keepingCapacity: true); l.z = nil; forget(l) }
        blindUntil = -.infinity; losingSince = nil
        endDetection()
    }

    private func forget(_ l: Link) { l.disturbedSince = nil; l.calmSince = nil; l.settled = nil; l.leftSince = nil; l.levelChanged = false }

    private func endDetection() { detectedSince = nil; aboveSince = nil; belowSince = nil }

    // MARK: Tick

    /// Call about 5 times per second.
    public func tick(_ now: TimeInterval) -> RadioReading {
        for l in links {
            let keep = now - max(config.calibration, config.shiftAfter) - 5
            if let first = l.samples.first, first.time < keep - 5 { l.samples.removeAll { $0.time < keep } }
        }
        guard !links.isEmpty else { return reading(.noEmitters) }
        guard let still else { return reading(.phoneUnknown) }
        guard still else { return reading(.phoneMoving) }
        guard now - stillSince >= config.settle else { return reading(.settling) }

        switch mode {
        case .idle:
            for l in links { l.samples.removeAll { $0.time < stillSince + config.settle } }
            mode = .calibrating(since: now)
            nextCheck = now + config.calibration
            return reading(.calibrating(progress: 0, disturbed: false))
        case .calibrating(let since):
            return calibrate(now, since: since)
        case .verifying(let since):
            return verify(now, since: since)
        case .running:
            return run(now)
        }
    }

    private func calibrate(_ now: TimeInterval, since: TimeInterval) -> RadioReading {
        let elapsed = now - since, c = config
        guard elapsed >= c.calibration else {
            return reading(.calibrating(progress: elapsed / c.calibration, disturbed: false))
        }
        if now >= nextCheck {
            nextCheck = now + 2
            var good = 0, unstable = 0, late = 0, sparse = 0
            var results: [(Link, LinkBaseline?, LinkStatus)] = []
            for l in links {
                switch assess(l, now) {
                case .good(let b): good += 1; results.append((l, b, .active))
                case .unstable: unstable += 1; results.append((l, nil, .unstable))
                case .late: late += 1; results.append((l, nil, .learning))
                case .sparse: sparse += 1; results.append((l, nil, .sparse))
                case .notHeard: results.append((l, nil, .notHeard))
                }
            }
            for (l, _, s) in results { l.status = s == .active ? .learning : s }
            let isPatient = elapsed < c.calibrationPatience
            if good > 0, unstable == 0 || !isPatient {
                for (l, b, s) in results { if let b { learned(l, b, now) } else { l.baseline = nil; l.status = s; forget(l) } }
                calibratedAt = now
                lastDisturbed = -.infinity
                resumedAt = -.infinity
                endDetection()
                mode = .running; learnProblem = nil
                nextCheck = now + 5
                return run(now)
            }
            // People who move cannot make a device send more rarely, so that is said at once and nobody keeps still for nothing.
            learnProblem = if good + unstable + late + sparse == 0 { .noSignal }
                else if good + unstable + late == 0 { .cannotLearn(.sparse) }
                else if isPatient || late > 0 { nil }
                else { .cannotLearn(.unstable) }
        }
        return reading(learnProblem ?? .calibrating(progress: 0.99, disturbed: true))
    }

    private func assess(_ l: Link, _ now: TimeInterval) -> QuietCheck.Verdict {
        QuietCheck.assess(l.samples.filter { $0.time > now - config.calibration }, duration: config.calibration, now: now, config: config)
    }

    private func learned(_ l: Link, _ b: LinkBaseline, _ now: TimeInterval) {
        l.baseline = b; l.status = .active; l.driftCursor = now; l.noise = CalmNoise()
        forget(l)
    }

    /// A device that could not be learned with the others (chosen or switched on later) gets its own minute while the rest is
    /// measured, provided that nothing moved in that minute. One that was heard well and never became steady stays out: asked
    /// often enough, a carried device passes the check by chance.
    private func learnLate(_ now: TimeInterval) {
        guard now >= nextCheck else { return }
        nextCheck = now + 5
        let isCalm = detectedSince == nil && now - max(lastDisturbed, resumedAt) > config.calibration
        for l in links where l.baseline == nil && l.status != .unstable {
            switch assess(l, now) {
            case .good(let b): if isCalm { learned(l, b, now) } else { l.status = .learning }
            case .unstable: l.status = isCalm ? .unstable : .learning
            case .late: l.status = .learning
            case .sparse: l.status = .sparse
            case .notHeard: l.status = .notHeard
            }
        }
    }

    /// After a tap or a pause the old baseline may still fit. If it does not, record a new one; never guess.
    private func verify(_ now: TimeInterval, since: TimeInterval) -> RadioReading {
        if since.isNaN {
            for l in links { l.samples.removeAll { $0.time < stillSince + config.settle } }
            mode = .verifying(since: now)
            return reading(.verifying)
        }
        let c = config
        guard now - since >= c.verify else { return reading(.verifying) }
        var zs: [(z: Double, w: Double)] = [], usable = 0
        for l in links where l.baseline != nil && l.status != .missing {
            usable += 1
            let v = l.samples.filter { $0.time > since }.map(\.rssi)
            if v.count >= config.minSamples, let z = l.baseline?.z(v) { zs.append((z, l.baseline!.score)) }
        }
        if zs.count > 0, zs.count * 2 >= usable, zs.allSatisfy({ $0.z < c.enterZ }), fuse(zs) < c.leaveZ {
            mode = .running
            resumedAt = now
            for l in links { l.driftCursor = now }
            return run(now)
        }
        recalibrate()
        return tick(now)
    }

    private func run(_ now: TimeInterval) -> RadioReading {
        let c = config
        learnLate(now)
        var windows: [(link: Link, baseline: LinkBaseline, width: TimeInterval, values: ArraySlice<RadioSample>)] = []
        var expected = 0.0, got = 0.0, starved = 0
        for l in links {
            l.levelChanged = false
            guard let b = l.baseline else { l.z = nil; continue }
            // A device that has left says nothing about movement.
            if now - (l.lastHeard ?? -.infinity) > max(5, 8 / b.rate) {
                l.status = .missing; l.z = nil; forget(l)
                continue
            }
            if l.status == .missing { l.status = .active; l.samples.removeAll { $0.time < now - 1 } }

            let width = min(max(c.window, 5 / b.rate), c.maxWindow)
            var from = l.samples.count
            while from > 0, l.samples[from - 1].time > now - width { from -= 1 }
            let values = l.samples[from...]
            let want = b.rate * width
            expected += want; got += Double(values.count)
            if Double(values.count) < 0.7 * want { starved += 1 }
            windows.append((l, b, width, values))
        }
        guard !windows.isEmpty else {
            endDetection()
            return reading(.noSignal)
        }

        // Too few packets get through to notice somebody walking by. That is not a quiet home, and garbled packets from
        // that time must be out of the window before measuring goes on.
        let losing = windows.count >= 2 && expected >= 8 && got < 0.6 * expected && starved * 2 > windows.count
        if !losing { losingSince = nil } else if losingSince == nil { losingSince = now }
        // Advertisements arrive irregularly, so a single thin window happens in a quiet band as well.
        if let since = losingSince, now - since >= c.lossHold { blindUntil = now + c.window }
        if now < blindUntil {
            endDetection()
            resumedAt = now
            for l in links { l.z = nil }
            return reading(.interference)
        }

        var zs: [(z: Double, w: Double)] = [], used: [Link] = []
        for (l, baseline, width, values) in windows {
            guard values.count >= c.minSamples else {
                l.z = nil
                if l.status == .active { l.status = .thin }
                continue
            }
            if l.status == .thin { l.status = .active }
            var b = baseline
            let first = values.first!.time, last = values.last!.time
            let plain: Double
            if let e = l.evaluated, e.first == first, e.last == last, e.count == values.count { plain = e.z } else {
                plain = b.z(values.map(\.rssi))
                l.evaluated = (first, last, values.count, plain)
            }
            l.noise.note(plain, now: now, every: width)
            let z = followLevel(l, &b, quietZ: plain / l.noise.scale, window: values.map(\.rssi), width: width, now: now)
            l.baseline = b
            l.z = z
            // A stand-in level from a few seconds is worth less than the recorded one.
            if l.status == .active { zs.append((z, b.score * (l.levelChanged ? 0.5 : 1))); used.append(l) }
        }

        var out = reading(.running)
        out.linksUsed = used.count
        let fused = zs.isEmpty ? 0 : fuse(zs)
        out.fusedZ = fused

        // Time hysteresis: windows overlap, so a crossing of the threshold must last, and so must the calm after it.
        if detectedSince == nil {
            if fused >= c.enterZ, !losing {
                if aboveSince == nil { aboveSince = now }
                if now - aboveSince! >= c.enterHold { detectedSince = aboveSince; belowSince = nil }
            } else { aboveSince = nil }
        } else if fused < c.leaveZ {
            if belowSince == nil { belowSince = now }
            if now - belowSince! >= c.leaveHold { endDetection() }
        } else { belowSince = nil }

        if let d = detectedSince {
            out.detected = true
            out.detectedFor = now - d
            out.strongest = used.max { ($0.z ?? 0) < ($1.z ?? 0) }.flatMap { ($0.z ?? 0) >= c.leaveZ ? $0.id : nil }
        } else {
            out.changed = used.filter(\.levelChanged).max { ($0.evaluated?.z ?? 0) < ($1.evaluated?.z ?? 0) }?.id
        }
        let raw = scale(fused)
        out.motion = out.detected ? max(raw, 0.5) : min(raw, 0.49)

        if out.detected || fused >= 0.9 * c.enterZ { lastDisturbed = now }
        followDrift(now)

        // Heuristic weight for the shell's fusion, not a probability: more links, better links, fresher baseline.
        if !used.isEmpty {
            let links = 1 - pow(0.55, Double(used.count))
            let quality = Stats.mean(zs.map(\.w))
            let age = 0.5 + 0.5 * exp(-(now - calibratedAt) / 7200)
            out.confidence = links * quality * age * min(got / expected, 1)
        }
        return out
    }

    private func fuse(_ zs: [(z: Double, w: Double)]) -> Double {
        guard zs.count > 1 else { return zs.first?.z ?? 0 }
        let sum = zs.reduce(0) { $0 + $1.w * $1.z }
        let w = zs.reduce(0) { $0 + $1.w }, w2 = zs.reduce(0) { $0 + $1.w * $1.w }
        let stouffer = sum / (w2 + config.linkCorrelation * (w * w - w2)).squareRoot()
        let strongest = Double(zs.count) * Stats.upperTail(zs.map(\.z).max() ?? 0)
        return Stats.zScore(upperTail: min(1, 2 * min(Stats.upperTail(stouffer), strongest)))
    }

    private func scale(_ z: Double) -> Double { z <= 0 ? 0 : z / (z + config.enterZ) }

    /// The quiet recording can only tell that a path is not as it was. Somebody who sat down in it changes its level and then
    /// moves no more. So a disturbed link is also compared with the level it had a few seconds ago: once that level is as
    /// steady as in the quiet recording and the current window agrees with it, there is a change but no movement, and only
    /// leaving that level too counts as movement. Returns the z score against the level that applies.
    ///
    /// The new level is shown, never learned: after `shiftAfter` the link is taken out until it returns or is calibrated again.
    private func followLevel(_ l: Link, _ b: inout LinkBaseline, quietZ: Double, window: [Double], width: TimeInterval, now: TimeInterval) -> Double {
        let c = config
        guard quietZ >= c.leaveZ else {
            if l.calmSince == nil { l.calmSince = now }
            if now - l.calmSince! >= 10 {
                l.disturbedSince = nil; l.settled = nil
                if l.status == .shifted || l.status == .checking { l.status = .active }
            }
            return quietZ
        }
        l.calmSince = nil
        if l.disturbedSince == nil { l.disturbedSince = now }
        // The new identifier does not fit the old recording.
        if l.status == .checking, now - l.disturbedSince! >= c.shiftAfter { l.status = .shifted }

        /// One steady level with no more spread, and no more wandering from second to second, than in the quiet recording.
        func fit(from: TimeInterval, to: TimeInterval) -> SettledLevel? {
            let recent = l.samples.filter { $0.time > from && $0.time <= to }
            guard let m = LevelModel.fit(recent.map(\.rssi), maxLevels: c.maxLevels, minSigma: b.model.sigma),
                  m.sigma <= 1.3 * b.model.sigma + 0.1, Stats.wander(recent, length: 1) <= b.wander + 1 else { return nil }
            return SettledLevel(model: m, since: from, fitted: now)
        }
        func score(_ s: SettledLevel) -> Double { b.z(window, against: s.test) / l.noise.scale }

        var z = l.settled.map(score) ?? .infinity
        if z < c.leaveZ, let s = l.settled {
            l.leftSince = nil
            // More samples of the same level describe it better; a level that spreads out was not one.
            if now - s.fitted >= 5, now - s.since < c.calibration {
                l.settled = fit(from: s.since, to: now)
                if l.settled == nil { z = .infinity }
            }
        } else {
            if l.leftSince == nil { l.leftSince = now }
            if now - l.leftSince! >= 2 { l.settled = nil }
            if now >= l.nextFit {
                l.nextFit = now + 1
                // A short stretch answers soon; a longer one is needed when a channel was not heard in it.
                let end = now - width, span = max(c.settledSpan, 12 / b.rate)
                for start in [end - span, end - 2.5 * span] where z >= c.leaveZ && start > l.disturbedSince! - 1 {
                    if let s = fit(from: start, to: end), score(s) <= 0 { l.settled = s; l.leftSince = nil; z = score(s) }
                }
            }
        }
        if z < c.leaveZ, let s = l.settled {
            l.levelChanged = true; l.changedAt = now
            if l.status == .active, now - l.disturbedSince! >= c.shiftAfter, now - s.since >= c.calibration { l.status = .shifted }
        }
        return min(quietZ, z)
    }

    /// Follows temperature-like drift. A sample is used only 30 s later, and only if the whole minute around it was calm,
    /// so neither the beginning nor the tail of an event can leak into the baseline.
    private func followDrift(_ now: TimeInterval) {
        let c = config
        for l in links {
            let limit = now - c.driftGuard
            guard var b = l.baseline, l.status == .active else { l.driftCursor = limit; l.noise.discard(until: limit); continue }
            guard now - max(lastDisturbed, l.changedAt) > 2 * c.driftGuard, now - resumedAt > c.driftGuard else {
                l.driftCursor = max(l.driftCursor, limit); l.noise.discard(until: limit)
                continue
            }
            guard limit - l.driftCursor >= 1 else { continue }
            l.noise.accept(until: limit)
            for s in l.samples where s.time > l.driftCursor && s.time <= limit {
                let k = b.model.nearest(s.rssi), d = s.rssi - b.model.levels[k]
                guard abs(d) < 2.5 * b.model.sigma else { continue }
                b.model.levels[k] += d / (b.rate * max(b.model.weights[k], 0.1) * c.driftTime)
            }
            l.driftCursor = limit
            if zip(b.model.levels, b.origin).contains(where: { abs($0 - $1) > c.maxDrift }) { l.status = .shifted }
            l.baseline = b
        }
    }

    private func reading(_ phase: RadioPhase) -> RadioReading {
        let live = phase == .running
        return RadioReading(phase: phase, links: links.map { l in
            LinkReading(id: l.id, status: l.status, disturbance: live ? l.z.map(scale) : nil, z: live ? l.z : nil,
                        lastRSSI: l.lastRSSI, lastHeard: l.lastHeard, rate: l.baseline?.rate, score: l.baseline?.score,
                        levels: l.baseline?.model.levels ?? [], levelChanged: live && l.levelChanged)
        })
    }
}
