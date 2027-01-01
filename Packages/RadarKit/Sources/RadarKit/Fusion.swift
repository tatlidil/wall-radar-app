import Foundation

/// The four things the app is allowed to say. There is deliberately no "empty": a phone cannot measure that.
public enum HomeStatus: String, Codable, Sendable, CaseIterable {
    case calm, motion, unsure, noReading
    public var title: String {
        switch self {
        case .calm: L("Sakin", "Quiet")
        case .motion: L("Hareket var", "Movement")
        case .unsure: L("Emin değilim", "Not sure")
        case .noReading: L("Ölçüm yok", "No reading")
        }
    }
}

public extension Evidence {
    /// A camera node decides itself whether a subject moves, against the jitter of its own positions. It sends exactly
    /// 0.5 for "seen, standing still" and more for measured movement, from 0.55 for a slow cat.
    static let movingInView = 0.53
    /// This one value stands for measured movement. The same limits as in fusion.
    var showsMotion: Bool {
        kind != .xray && motionMeasured && motion >= (kind == .camera && subject != nil ? Self.movingInView : 0.5)
    }
}

public extension SensorKind {
    /// Short source name for status lines and the log.
    var title: String {
        switch self {
        case .contact: L("Duvar", "Wall")
        case .radio: L("Radyo", "Radio")
        case .sonar: "Sonar"
        case .camera: L("Kamera", "Camera")
        case .xray: L("Tarama", "Scan")
        }
    }
}

/// What fusion concluded about one sensor.
public struct SensorReading: Sendable, Equatable, Identifiable {
    public enum Verdict: Sendable, Equatable {
        /// Counted, above its own threshold.
        case motion
        /// Counted, clearly below its own threshold.
        case quiet
        /// Counted, but too close to the threshold or too weak to lean on.
        case unclear
        /// Was measuring; the last value is too old to count.
        case stale
        /// Sees somebody but could not measure whether they move, with the engine's own reason.
        /// Speaks neither for motion nor for quiet.
        case unmeasured(Phrase)
        /// Learning the quiet level.
        case calibrating(Double)
        /// Not counted, with the engine's own reason.
        case blind(Phrase)
        /// Started, nothing received yet.
        case waiting
    }
    public var kind: SensorKind
    public var verdict: Verdict
    /// Seconds since the last value, nil when there never was one.
    public var age: TimeInterval?
    public var detail: Phrase?
    public var roomID: UUID?
    public var id: SensorKind { kind }
    public var counts: Bool {
        switch verdict { case .motion, .quiet, .unclear, .unmeasured: true; default: false }
    }
}

public extension FusedReading {
    /// Nothing a viewer can see differs, so nothing needs to be published or drawn again. Ages count in the unit on screen
    /// ("3 dk önce"), and a sensor's own age only once its data stopped, the only time it is shown.
    /// A text that counts on by itself ("Bu durum: 5 dk", from `since`) needs its own TimelineView.
    func looksSame(as other: FusedReading) -> Bool {
        guard status == other.status, hintsMotion == other.hintsMotion, simulated == other.simulated, since == other.since,
              roomIDs == other.roomIDs, agreeing == other.agreeing, seen == other.seen, explanation == other.explanation,
              canReachMotion == other.canReachMotion, canReachHint == other.canReachHint,
              age.map(Words.ago) == other.age.map(Words.ago), sensors.count == other.sensors.count else { return false }
        return zip(sensors, other.sensors).allSatisfy { $0.looksSame(as: $1) }
    }
}

public extension SensorReading {
    func looksSame(as other: SensorReading) -> Bool {
        guard kind == other.kind, detail == other.detail, roomID == other.roomID else { return false }
        switch (verdict, other.verdict) {
        case (.calibrating(let a), .calibrating(let b)): return Words.percent(a) == Words.percent(b)
        case (.stale, .stale): return age.map(Words.ago) == other.age.map(Words.ago)
        default: return verdict == other.verdict
        }
    }
}

public struct FusedReading: Sendable, Equatable {
    public var status: HomeStatus
    /// Rooms named by the sensors that see motion, strongest first. Empty when no sensor can tell.
    public var roomIDs: [UUID]
    /// Sensors that support `status`. For `.unsure`, the ones that hint at motion.
    public var agreeing: [SensorKind]
    public var sensors: [SensorReading]
    /// Age of the freshest value that counted. With no counted value: age of the last one ever received.
    public var age: TimeInterval?
    /// Status has been the same since (seconds since reference date).
    public var since: TimeInterval
    /// `.unsure` because something hints at motion, as opposed to simply not knowing.
    public var hintsMotion: Bool
    public var simulated: Bool
    /// One short sentence that explains the status.
    public var explanation: String
    /// Who a camera sees, or whose voice was heard, right now. Independent of `status`: a sleeping cat is seen but calm.
    public var seen: [NamedSubject] = []
    /// The sensors that count now could reach "Hareket var" if there were motion. False for radio alone, for example:
    /// then no amount of motion gives a certain result, and "nothing reported" means nothing.
    public var canReachMotion = true
    /// The same for a mere hint of motion.
    public var canReachHint = true

    public static func none(at now: TimeInterval) -> FusedReading {
        FusedReading(status: .noReading, roomIDs: [], agreeing: [], sensors: [], age: nil, since: now,
                     hintsMotion: false, simulated: false, explanation: L("Şu an çalışan sensör yok.", "No sensor is running."))
    }
}

/// Combines the evidence of all sensors into one calm statement. Pure: time always comes from outside.
///
/// The weights below are cautious design choices, not measured accuracies. They encode three rules:
/// a weak or indirect sensor alone never reaches a certain result, two agreeing sensors may,
/// and a sensor that stopped talking stops counting.
public struct FusionEngine: Sendable {
    public struct Config: Sendable {
        /// Seconds a value stays usable. Longer for radio, whose advertisements arrive irregularly.
        public var freshness: [SensorKind: TimeInterval] = [.contact: 4, .radio: 8, .sonar: 3, .camera: 4]
        /// Upper limit on how much one sensor may weigh, whatever confidence it reports. Radio is an indirect
        /// measurement (a signal path changed), so its ceiling is below `enter`.
        public var ceiling: [SensorKind: Double] = [.contact: 0.9, .radio: 0.55, .sonar: 0.9, .camera: 1]
        /// Motion score to enter and to leave "Hareket var".
        public var enter = 0.62
        public var leave = 0.35
        /// Score that counts as a hint, giving "Emin değilim".
        public var hint = 0.25
        /// Combined quiet score needed for "Sakin".
        public var calm = 0.6
        /// Seconds a new conclusion must hold before it is shown.
        public var motionDwell: TimeInterval = 0.8
        public var calmDwell: TimeInterval = 4
        public var unsureDwell: TimeInterval = 1.5
        /// Smoothing of each sensor's motion value: quick up, slow down, so pauses between steps do not flicker.
        public var attack: TimeInterval = 0.5
        public var release: TimeInterval = 2.5
        /// A camera that loses and finds a subject's place again and again must not flip between calm and unsure.
        public var unmeasuredHold: TimeInterval = 2
        public init() {}
    }

    private struct Track: Sendable {
        /// Newest value with measured motion.
        var last: Evidence?
        /// Newest value without: somebody is seen, movement unknown.
        var unmeasured: Evidence?
        var level = 0.0
        var state: SensorState = .idle
        var stateKnown = false
        /// Values since the last gap; one lone value is never enough for a certain result.
        var count = 0
        /// The movement in `level` was one single knock. Stays while the level dies away after it.
        var isLone = false
        /// A camera sends one value per subject in one go; the most active one speaks for the sensor.
        var batchAt = -TimeInterval.infinity
        var beforeBatch = (level: 0.0, time: -TimeInterval.infinity)
        /// Named subjects and when they were last measured.
        var seen: [NamedSubject: TimeInterval] = [:]
    }

    public let config: Config
    /// A live engine drops simulated values and a demo engine drops real ones, so the two can never mix.
    public let acceptsSimulated: Bool

    private var tracks: [SensorKind: Track] = [:]
    private var status: HomeStatus = .noReading
    private var since: TimeInterval?
    private var pending: (status: HomeStatus, since: TimeInterval)?
    private var clock: TimeInterval = -.infinity

    public init(config: Config = Config(), simulated: Bool = false) {
        self.config = config; self.acceptsSimulated = simulated
    }

    private func window(_ kind: SensorKind) -> TimeInterval { config.freshness[kind] ?? 3 }

    // MARK: Input

    public mutating func setState(_ kind: SensorKind, _ state: SensorState) {
        guard kind != .xray else { return }
        var t = tracks[kind] ?? Track()
        if t.stateKnown, t.state != .running, state == .running {
            // A new measuring run. Values from before the pause must not support it.
            t = Track()
        }
        t.state = state; t.stateKnown = true
        tracks[kind] = t
    }

    /// `now` is this phone's clock. A second phone's clock may run ahead; its values are never treated as newer than now.
    public mutating func ingest(_ evidence: Evidence, at now: TimeInterval) {
        // A scan is geometry made earlier, it cannot say anything about this moment.
        guard evidence.kind != .xray, evidence.simulated == acceptsSimulated else { return }
        guard evidence.time.isFinite, evidence.motion.isFinite, evidence.confidence.isFinite else { return }
        var e = evidence
        e.time = min(e.time, now)
        // Slow is not doubtful: however slowly a subject walks, the camera measured that it does.
        if e.kind == .camera, e.subject != nil, e.showsMotion { e.motion = max(e.motion, 0.77) }
        var t = tracks[e.kind] ?? Track()
        if let named = NamedSubject(e) { t.seen[named] = max(e.time, t.seen[named] ?? e.time) }
        defer { tracks[e.kind] = t }

        guard e.motionMeasured else {
            // Its `motion` carries no meaning, so it never touches the level.
            if e.time >= t.unmeasured?.time ?? -.infinity { t.unmeasured = e }
            return
        }
        if let last = t.last, now - t.batchAt < 0.05 {
            guard e.motion > last.motion else { return }
            e.time = max(e.time, last.time)
        } else {
            if let last = t.last, e.time < last.time { return }
            t.beforeBatch = (t.level, t.last?.time ?? -.infinity)
            t.batchAt = now
            t.count = e.time - t.beforeBatch.time > window(e.kind) ? 1 : t.count + 1
        }
        let dt = e.time - t.beforeBatch.time
        if dt > window(e.kind) {
            t.level = e.motion
        } else {
            let before = t.beforeBatch.level, tau = e.motion > before ? config.attack : config.release
            t.level = before + (e.motion - before) * (1 - exp(-max(dt, 0.02) / tau))
        }
        if e.motion >= 0.5 { t.isLone = e.isLone } else if t.level < 0.4 { t.isLone = false }
        t.last = e
    }

    /// Forget a sensor completely, e.g. when the user turned it off.
    public mutating func remove(_ kind: SensorKind) { tracks[kind] = nil }

    // MARK: Output

    public mutating func evaluate(at now: TimeInterval) -> FusedReading {
        if now < clock - 5 {
            // The device clock was set back; old ages would be meaningless.
            tracks = tracks.mapValues { old in
                var t = Track(); t.state = old.state; t.stateKnown = old.stateKnown; return t
            }
            pending = nil; since = nil; status = .noReading
        }
        clock = now

        let sensors = SensorKind.allCases.compactMap { kind in tracks[kind].flatMap { reading(kind, $0, now) } }
        let counted = sensors.filter(\.counts).map(\.kind)
        let motionScore = bestMotion(counted)
        let quietScore = 1 - counted.reduce(1.0) { $0 * (1 - quietWeight($1) * quietness($1)) }

        let wanted: HomeStatus
        if counted.isEmpty {
            wanted = .noReading
        } else if motionScore.value >= config.enter || (status == .motion && motionScore.value >= config.leave) {
            wanted = .motion
        } else if motionScore.value < config.hint, quietScore >= config.calm, !counted.contains(where: hasUnmeasured) {
            wanted = .calm
        } else {
            wanted = .unsure
        }
        step(to: wanted, now: now)

        let hints = motionScore.value >= config.hint
        let supporters = motionScore.kinds
        let agreeing: [SensorKind]
        switch status {
        case .motion: agreeing = supporters
        case .calm: agreeing = sensors.filter { $0.verdict == .quiet }.map(\.kind)
        case .unsure: agreeing = hints ? supporters : []
        case .noReading: agreeing = []
        }
        let showsRooms = status == .motion || (status == .unsure && hints)
        let ages = sensors.filter { counted.isEmpty || $0.counts }.compactMap(\.age)
        let reading = FusedReading(
            status: status,
            roomIDs: showsRooms ? rooms(counted) : [],
            agreeing: agreeing, sensors: sensors, age: ages.min(), since: since ?? now,
            hintsMotion: status == .unsure && hints,
            simulated: acceptsSimulated && !counted.isEmpty,
            explanation: "",
            seen: counted.flatMap { kind in
                (tracks[kind]?.seen ?? [:]).filter { now - $0.value <= window(kind) }.keys.sorted { $0.title < $1.title }
            },
            canReachMotion: reach(counted) >= config.enter, canReachHint: reach(counted) >= config.hint)
        return explained(reading, now)
    }

    private func isFresh(_ kind: SensorKind) -> Bool { tracks[kind]?.last.map { clock - $0.time <= window(kind) } ?? false }

    /// Right now this sensor sees somebody whose movement it cannot measure.
    private func hasUnmeasured(_ kind: SensorKind) -> Bool {
        guard let t = tracks[kind], let u = t.unmeasured else { return false }
        return clock - u.time <= ((t.last?.time ?? -.infinity) > u.time ? min(config.unmeasuredHold, window(kind)) : window(kind))
    }

    /// A camera that sees somebody standing still reports exactly the threshold, 0.5: seen, but not moving.
    private func seesStill(_ kind: SensorKind) -> Bool { kind == .camera && tracks[kind]?.last?.subject != nil }

    /// 0 below the sensor's threshold band, 1 above it. 0.5 is the detection threshold by contract.
    private func activity(_ kind: SensorKind) -> Double {
        guard isFresh(kind) else { return 0 }
        let level = ((tracks[kind]?.level ?? 0) - (seesStill(kind) ? 0.52 : 0.4)).clamped(0, 0.25) / 0.25
        // However hard, a single knock alone stays a hint under `enter`; together with a second method it may decide.
        return tracks[kind]?.isLone == true ? min(level, 0.6) : level
    }
    private func quietness(_ kind: SensorKind) -> Double {
        guard isFresh(kind), !hasUnmeasured(kind) else { return 0 }
        return ((seesStill(kind) ? 0.62 : 0.45) - (tracks[kind]?.level ?? 1)).clamped(0, 0.1) / 0.1
    }
    private func cap(_ kind: SensorKind) -> Double { config.ceiling[kind] ?? 0.5 }
    /// What a value from this sensor may weigh. One lone value after a gap may hint, but not decide.
    private func weight(_ kind: SensorKind, _ confidence: Double) -> Double {
        min(confidence, cap(kind)) * ((tracks[kind]?.count ?? 0) >= 2 ? 1 : 0.5)
    }
    private func weight(_ kind: SensorKind) -> Double { weight(kind, tracks[kind]?.last?.confidence ?? 0) }
    private func quietWeight(_ kind: SensorKind) -> Double {
        weight(kind, tracks[kind]?.last.map { $0.quietConfidence ?? $0.confidence } ?? 0)
    }

    /// The highest motion score these sensors could give together if all of them saw motion as clearly as they can.
    private func reach(_ counted: [SensorKind]) -> Double {
        let able = counted.filter { isFresh($0) }
        return groups(able).map { kinds in
            1 - kinds.reduce(1.0) { rest, kind in
                guard let e = tracks[kind]?.last else { return rest }
                // A camera that sees nobody says how sure it is of that: 0.5 in good light, less in poor light.
                // Somebody in view would be reported with up to twice as much.
                let confidence = max(e.possibleConfidence ?? 0, kind == .camera && e.subject == nil ? 2 * e.confidence : e.confidence)
                return rest * (1 - min(confidence, cap(kind)))
            }
        }.max() ?? 0
    }

    /// Sensors that can be talking about the same place.
    private func groups(_ kinds: [SensorKind]) -> [[SensorKind]] {
        let named = Set(kinds.compactMap { tracks[$0]?.last?.roomID })
        return named.isEmpty ? [kinds] : named.map { room in
            kinds.filter { tracks[$0]?.last?.roomID == nil || tracks[$0]?.last?.roomID == room }
        }
    }

    /// Noisy-OR over sensors that can be talking about the same place: two weak hints from two different
    /// rooms do not add up to a certain result.
    private func bestMotion(_ counted: [SensorKind]) -> (value: Double, kinds: [SensorKind]) {
        let active = counted.filter { activity($0) > 0 }
        let scored = groups(active).map { kinds in
            (value: 1 - kinds.reduce(1.0) { $0 * (1 - weight($1) * activity($1)) }, kinds: kinds)
        }
        guard let best = scored.max(by: { $0.value < $1.value }) else { return (0, []) }
        // Sensors that see motion in another room are still reported as sources.
        return (best.value, active)
    }

    private func rooms(_ counted: [SensorKind]) -> [UUID] {
        var score: [UUID: Double] = [:]
        for kind in counted where activity(kind) > 0 {
            if let room = tracks[kind]?.last?.roomID { score[room, default: 0] += weight(kind) * activity(kind) }
        }
        return score.sorted { ($0.value, $0.key.uuidString) > ($1.value, $1.key.uuidString) }.map(\.key)
    }

    private mutating func step(to wanted: HomeStatus, now: TimeInterval) {
        if since == nil { since = now }
        guard wanted != status else { pending = nil; return }
        if pending?.status != wanted { pending = (wanted, now) }
        let dwell: TimeInterval
        switch wanted {
        // Losing all data, or getting the first data, is shown at once.
        case .noReading: dwell = 0
        case .motion: dwell = config.motionDwell
        case .calm: dwell = config.calmDwell
        case .unsure: dwell = status == .noReading ? 0 : config.unsureDwell
        }
        let elapsed = now - (pending?.since ?? now)
        if elapsed >= dwell {
            status = wanted; since = now; pending = nil
        } else if status == .noReading {
            // Data is arriving again but nothing is settled yet.
            status = .unsure; since = now
        }
    }

    private func reading(_ kind: SensorKind, _ t: Track, _ now: TimeInterval) -> SensorReading? {
        let newest = [t.last, t.unmeasured].compactMap(\.self).max { $0.time < $1.time }
        let age = newest.map { max(0, now - $0.time) }
        var r = SensorReading(kind: kind, verdict: .waiting, age: age, detail: (t.last ?? newest)?.detail, roomID: (t.last ?? newest)?.roomID)
        if t.stateKnown {
            switch t.state {
            case .idle: return nil
            case .calibrating(let p): r.verdict = .calibrating(p.clamped(0, 1)); return r
            case .paused(let why), .unavailable(let why): r.verdict = .blind(why); return r
            case .running: break
            }
        }
        guard let age else { return r }
        if age > window(kind) { r.verdict = .stale; return r }
        let moves = isFresh(kind) && (seesStill(kind) ? activity(kind) > 0.2 : t.level >= 0.5) && (t.last?.confidence ?? 0) >= 0.05
        if moves {
            r.verdict = .motion
            // The level dies away slowly. The words of the newest value would say "quiet" under a movement.
            if t.last?.showsMotion == false { r.detail = Phrase("Hareket az önce kesildi", "The movement just stopped") }
            return r
        }
        if hasUnmeasured(kind), let u = t.unmeasured { r.verdict = .unmeasured(u.detail); r.detail = u.detail; r.roomID = u.roomID; return r }
        r.verdict = (t.last?.confidence ?? 0) >= 0.05 && !provesLittle(kind) && quietness(kind) > 0.3 ? .quiet : .unclear
        return r
    }
    /// A sensor that says its own silence proves little is not listed as quiet, and its own words say why.
    private func provesLittle(_ kind: SensorKind) -> Bool {
        guard let e = tracks[kind]?.last, let quiet = e.quietConfidence else { return false }
        return quiet < e.confidence && quiet < config.calm
    }

    private func explained(_ reading: FusedReading, _ now: TimeInterval) -> FusedReading {
        var r = reading
        let names = Words.list(r.agreeing.map(\.title))
        switch r.status {
        case .motion:
            r.explanation = r.agreeing.count > 1 ? L("\(names) aynı anda hareket gösteriyor.", "\(names) show movement at the same time.")
                : L("\(names) hareket gösteriyor.", "\(names) shows movement.")
            if !r.sensors.contains(where: { $0.verdict == .motion && r.agreeing.contains($0.kind) }) { r.explanation = L("Hareket az önce kesildi.", "The movement just stopped.") }
        case .calm:
            let watched = r.seen.filter { $0.source == .camera }.map(\.subject.title)
            r.explanation = watched.isEmpty ? L("Algılanan hareket yok. Kıpırdamayan ya da çok hafif yürüyen biri fark edilmez.", "No movement detected. Somebody sitting still or stepping very lightly goes unnoticed.")
                : L("\(Words.list(watched)) kamerada, kıpırdamıyor.", "\(Words.list(watched)) on camera, not moving.")
        case .unsure where r.hintsMotion && r.agreeing.allSatisfy { tracks[$0]?.isLone == true }:
            r.explanation = L("Tek bir vuruş. Devamı gelmezse hareket sayılmaz.", "One single knock. It does not count as movement unless more follow.")
        case .unsure where r.hintsMotion:
            r.explanation = r.agreeing.count == 1
                ? L("Yalnız \(names) işaret veriyor. İkinci bir yöntem aç.", "Only \(names) shows a sign. Turn on a second method.")
                : L("\(names) zayıf işaret veriyor.", "\(names) give weak signs.")
        case .unsure where r.sensors.contains { hasUnmeasured($0.kind) && $0.counts }:
            let why = r.sensors.lazy.filter(\.counts).compactMap { hasUnmeasured($0.kind) ? tracks[$0.kind]?.unmeasured?.detail.text : nil }.first ?? ""
            r.explanation = L("\(why). Hareket edip etmediği belli değil.", "\(why). Cannot tell whether it moves.")
        case .unsure:
            let counted = r.sensors.filter(\.counts)
            if let why = counted.first(where: { provesLittle($0.kind) && quietness($0.kind) > 0.3 })?.detail, !why.isEmpty {
                r.explanation = why.text + "."
                break
            }
            r.explanation = counted.count == 1 && now - r.since > config.calmDwell * 2
                ? L("\(counted[0].kind.title) tek başına yetmiyor. İkinci bir yöntem aç.", "\(counted[0].kind.title) alone is not enough. Turn on a second method.")
                : L("Henüz yeterli veri yok. Biraz bekle.", "Not enough data yet. Wait a moment.")
        case .noReading:
            if let p = r.sensors.lazy.compactMap({ s -> Double? in if case .calibrating(let p) = s.verdict { p } else { nil } }).first {
                r.explanation = L("Sessiz hâli öğreniyor, \(Words.percent(p)). Bekle.", "Learning what quiet looks like, \(Words.percent(p)). Wait.")
            } else if let why = r.sensors.lazy.compactMap({ s -> String? in if case .blind(let why) = s.verdict { why.text } else { nil } }).first {
                r.explanation = why
            } else if r.sensors.contains(where: { $0.verdict == .stale }) {
                r.explanation = L("Sensörden yeni veri gelmiyor.", "No new data from the sensor.")
            } else {
                r.explanation = r.sensors.isEmpty ? L("Şu an çalışan sensör yok.", "No sensor is running.") : L("İlk veri bekleniyor.", "Waiting for the first data.")
            }
        }
        return r
    }
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { min(max(self, lo), hi) }
}
