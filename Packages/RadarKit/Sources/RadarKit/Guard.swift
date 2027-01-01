import Foundation

/// Guard mode logic. Pure; the app turns the returned actions into sound, screen and notification.
///
/// Every time here is `Uptime.now`, never the calendar time: a clock that is set back would keep alerts silent for as long.
/// Calendar time is only for the texts and rows the app makes out of the actions.
public struct GuardMachine: Sendable {
    public struct Config: Sendable, Equatable, Codable {
        /// Time to leave the house.
        public var exitDelay: TimeInterval = 60
        /// Also alert on "Emin değilim" with a hint of motion.
        public var alertOnHint = false
        /// After the exit delay, wait for this much quiet before arming.
        public var settle: TimeInterval = 5
        /// Arm anyway after measuring this long without quiet, so an endless noise cannot keep guard mode off unnoticed.
        /// Learning the quiet level may also take this long before it is reported as "no reading".
        public var settleLimit: TimeInterval = 90
        /// How long motion must hold before alerting. Fusion already smooths, this is on top.
        public var hold: TimeInterval = 1
        /// Hints are weaker, so they must last longer.
        public var hintHold: TimeInterval = 6
        /// Repeat the alert when motion goes on this long after the last alert.
        public var repeatAfter: TimeInterval = 120
        /// Report blindness after this long without any reading, or with sensors that cannot reach an alert.
        public var blindAfter: TimeInterval = 20
        /// How long the phone must be moved before that is an alert of its own.
        public var movedHold: TimeInterval = 1
        /// Longer than this between two updates and nobody was watching: iOS had stopped the app.
        public var longestGap: TimeInterval = 5
        public init() {}
    }
    /// Times are uptimes.
    public enum Phase: Sendable, Equatable {
        case off
        case leaving(until: TimeInterval)
        /// Waiting for a reading that can raise an alert, and for quiet.
        case settling(since: TimeInterval)
        case armed(since: TimeInterval)
        case alarm(since: TimeInterval)
    }
    public enum Action: Sendable, Equatable {
        case armed
        /// Certain only when fusion says "Hareket var". A hint, a single knock among them, is never certain.
        case alert(certain: Bool)
        /// The accelerometer measured that this phone is being moved or picked up.
        case phoneMoved
        /// Everybody has left, but nothing is being measured. Also comes before arming.
        case blind
        /// Measuring, but the sensors that are left can never raise an alert. Also comes before arming.
        case cannotAlert
        case sightRestored
    }
    public enum Blindness: Sendable, Equatable { case noReading, cannotAlert }

    public let config: Config
    public private(set) var phase: Phase = .off
    /// Set once it has lasted `blindAfter`, in every phase; during the exit delay without an action, because the user
    /// is still there to read it.
    public private(set) var blindness: Blindness?
    public var isBlind: Bool { blindness != nil }
    /// Armed, and this very moment an alert is possible. "Dinliyor" may be claimed only while this is true.
    public private(set) var isListening = false
    var isLeaving: Bool { if case .leaving = phase { true } else { false } }
    public var isWatching: Bool { switch phase { case .armed, .alarm: true; default: false } }
    /// Seconds during which no alert was possible, reported or not. Counted from arming, or from the end of the exit delay
    /// when blindness kept guard mode from arming.
    public private(set) var blindTotal: TimeInterval = 0
    private var quietSince: TimeInterval?
    private var ableSince: TimeInterval?
    private var learningSince: TimeInterval?
    private var motionSince: TimeInterval?
    private var hintSince: TimeInterval?
    private var blindSince: TimeInterval?
    private var lastAlert: (at: TimeInterval, certain: Bool)?
    private var movedSince: TimeInterval?
    private var lastMoved: TimeInterval?
    private var excusedUntil: TimeInterval = -.infinity
    private var lastLook: TimeInterval?
    private var wasBlindBeforeArming = false

    public init(config: Config = Config()) { self.config = config }

    public mutating func start(uptime now: TimeInterval) {
        self = GuardMachine(config: config)
        phase = .leaving(until: now + config.exitDelay)
    }
    public mutating func stop() { self = GuardMachine(config: config) }

    /// The user looked at the alarm. Keeps guarding; motion that goes on alerts again after `repeatAfter`.
    public mutating func acknowledge(uptime now: TimeInterval) {
        if case .alarm = phase {
            phase = .armed(since: now); lastAlert = (now, true)
            // The phone is probably in the hand that touched the button.
            lastMoved = now
        }
    }

    /// The app itself keeps a sensor off, e.g. during its own siren. Until then that is no news.
    public mutating func expectBlindness(untilUptime until: TimeInterval) { excusedUntil = max(excusedUntil, until) }

    /// - Parameters:
    ///   - now: `Uptime.now`. The reading keeps its own calendar times; they are not used here.
    ///   - phoneHandled: the accelerometer shows right now that this phone is being moved.
    public mutating func update(_ r: FusedReading, uptime now: TimeInterval, phoneHandled: Bool = false) -> [Action] {
        guard phase != .off else { return [] }
        let canAlert = r.status == .motion || r.canReachMotion || (config.alertOnHint && r.canReachHint)
        let lost: Blindness? = r.status == .noReading ? .noReading : canAlert ? nil : .cannotAlert
        let gap = max(0, now - (lastLook ?? now)), wasAway = gap > config.longestGap
        lastLook = now
        if wasAway { quietSince = nil; motionSince = nil; hintSince = nil; movedSince = nil }
        if lost != nil || wasAway { blindTotal += gap }
        var out = [follow(lost, r, now)].compactMap(\.self)

        switch phase {
        case .off: break
        case .leaving(let until):
            blindTotal = 0; out = []
            // What has been missing for a while is reported right away; the owner may still be at the door.
            // Learning starts over, now that nobody walks about, and gets its full time.
            if now >= until { phase = .settling(since: now); blindness = nil; learningSince = nil }
        case .settling:
            if blindness != nil { wasBlindBeforeArming = true; ableSince = nil }
            guard lost == nil else { quietSince = nil; break }
            ableSince = ableSince ?? now
            let quiet = !phoneHandled && (r.status == .calm || (r.status == .unsure && !r.hintsMotion))
            quietSince = quiet ? (quietSince ?? now) : nil
            let settled = quietSince.map { now - $0 >= config.settle } ?? false
            guard settled || now - (ableSince ?? now) >= config.settleLimit else { break }
            phase = .armed(since: now)
            if !wasBlindBeforeArming { blindTotal = 0 }
            out += [.armed] + watch(r, now, phoneHandled)
        case .armed, .alarm:
            out = watch(r, now, phoneHandled, news: out)
        }
        isListening = isWatching && lost == nil
        return out
    }

    /// Keeps `blindness`, and returns the news when it starts or ends.
    private mutating func follow(_ lost: Blindness?, _ r: FusedReading, _ now: TimeInterval) -> Action? {
        guard let lost else {
            blindSince = nil; learningSince = nil
            defer { blindness = nil }
            return isBlind ? .sightRestored : nil
        }
        blindSince = now < excusedUntil || isStillLearning(r, now) ? nil : (blindSince ?? now)
        if isBlind {
            blindness = lost
        } else if let since = blindSince, now - since >= config.blindAfter {
            blindness = lost
            return lost == .noReading ? .blind : .cannotAlert
        }
        return nil
    }

    /// Before arming, learning the quiet level is no failure. One allowance for all attempts together, so that a sensor
    /// that starts over and over is still reported. Radio does not count: it cannot raise an alert afterwards either.
    private mutating func isStillLearning(_ r: FusedReading, _ now: TimeInterval) -> Bool {
        let learns = !isWatching && r.sensors.contains {
            if case .calibrating = $0.verdict { $0.kind != .radio || config.alertOnHint } else { false }
        }
        guard learns else { return false }
        learningSince = learningSince ?? now
        return now - (learningSince ?? now) < config.settleLimit
    }

    private mutating func watch(_ r: FusedReading, _ now: TimeInterval, _ phoneHandled: Bool, news: [Action] = []) -> [Action] {
        var out: [Action] = []
        // First of all: a phone that is being moved cannot measure the wall any more, so nothing else would tell.
        movedSince = phoneHandled ? (movedSince ?? now) : nil
        if let since = movedSince, now - since >= config.movedHold, lastMoved.map({ now - $0 >= config.repeatAfter }) ?? true {
            lastMoved = now
            phase = .alarm(since: now)
            out.append(.phoneMoved)
        }
        out += news
        guard r.status != .noReading else { motionSince = nil; hintSince = nil; return out }

        motionSince = r.status == .motion ? (motionSince ?? now) : nil
        let hint = r.status == .motion || r.hintsMotion
        hintSince = hint ? (hintSince ?? now) : nil

        let certain = motionSince.map { now - $0 >= config.hold } ?? false
        let hinted = config.alertOnHint && (hintSince.map { now - $0 >= config.hintHold } ?? false)
        guard certain || hinted else { return out }
        // "Belki" must not swallow the certain alert that follows it.
        if let last = lastAlert, now - last.at < config.repeatAfter, last.certain || !certain { return out }
        lastAlert = (now, certain)
        phase = .alarm(since: now)
        out.append(.alert(certain: certain))
        return out
    }
}

/// One stretch of guard mode, for the log.
public struct GuardRun: Codable, Sendable, Hashable {
    public enum End: String, Codable, Sendable {
        case user
        /// The app left the screen and iOS stopped it.
        case leftApp
        /// No goodbye at all: crash, empty battery, restart. Found out at the next launch.
        case died
    }
    public var end: End
    /// Seconds without enough measurement for an alert.
    public var blind: TimeInterval
    /// True when it never got to listening at all. Missing in logs written by older versions.
    public var neverArmed: Bool?
    public init(end: End, blind: TimeInterval, neverArmed: Bool? = nil) { self.end = end; self.blind = blind; self.neverArmed = neverArmed }

    /// What a reader must know so that a row without alerts is not taken for a quiet home.
    public var remarks: [String] {
        var out: [String] = []
        if neverArmed == true { out.append(L("hiç dinleyemedi", "never got to listen")) }
        if blind >= 10 { out.append(L("\(Words.duration(blind)) yeterli ölçüm yoktu", "not enough data for \(Words.duration(blind))")) }
        switch end {
        case .user: break
        case .leftApp: out.append(L("uygulama ekrandan kalkınca durdu", "stopped when the app left the screen"))
        case .died: out.append(L("yarıda kesildi", "cut short"))
        }
        return out
    }
}

/// Guard mode ended without the user ending it.
public struct GuardInterruption: Codable, Sendable, Equatable {
    /// For `.died` the last sign of life, not the moment it died.
    public var at: TimeInterval
    public var cause: GuardRun.End
    public init(at: TimeInterval, cause: GuardRun.End) { self.at = at; self.cause = cause }
}

/// Keeps on disk that guard mode is running, so that a crash or an empty battery is reported at the next launch
/// instead of looking like a quiet day.
@MainActor public final class GuardJournal {
    private struct Record: Codable {
        /// Also the id of the log row, so that writing it twice changes nothing.
        var id = UUID()
        var started: TimeInterval
        /// Start of the row: the moment it was armed, or the end of the exit delay when nothing could be measured then.
        var armed: TimeInterval?
        /// Missing in records written by older versions.
        var neverArmed: Bool?
        var lastAlive: TimeInterval
        var blind: TimeInterval = 0
    }
    /// Seconds between two signs of life on disk.
    static let interval: TimeInterval = 10
    private static let recordKey = "guardRecord", interruptionKey = "guardInterruption"

    private let defaults: UserDefaults
    private var record: Record?
    private var written: TimeInterval = -.infinity
    /// Kept over launches until the user has seen it or starts guard mode again.
    public private(set) var interruption: GuardInterruption? {
        didSet { store(interruption, Self.interruptionKey) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        interruption = load(Self.interruptionKey)
    }

    /// Call once at launch. A record that is still there was never closed.
    public func recover(log: (HomeEvent) -> Void) {
        guard record == nil, let left: Record = load(Self.recordKey) else { return }
        interruption = GuardInterruption(at: left.lastAlive, cause: .died)
        if let e = Self.event(left, until: left.lastAlive, .died) { log(e) }
        // Last, so that dying right here repeats the report instead of losing it.
        defaults.removeObject(forKey: Self.recordKey)
    }

    public func begin(at now: TimeInterval) {
        interruption = nil
        record = Record(started: now, lastAlive: now)
        write(now)
    }

    /// Call with every update. `now` is calendar time, unlike the times inside the machine.
    public func beat(at now: TimeInterval, _ machine: GuardMachine) {
        // A run that is blind from the start has no arming moment, but its gap belongs in the log as well.
        let began = machine.isWatching || machine.isBlind && !machine.isLeaving
        beat(at: now, armedSince: began ? now - machine.blindTotal : nil,
             blind: machine.blindTotal, neverArmed: !machine.isWatching)
    }

    func beat(at now: TimeInterval, armedSince: TimeInterval?, blind: TimeInterval, neverArmed: Bool = false) {
        guard var r = record else { return }
        let news = r.armed == nil && armedSince != nil || r.neverArmed == true && !neverArmed
        r.lastAlive = now; r.blind = blind; r.armed = r.armed ?? armedSince
        // Once armed, it stays that way.
        r.neverArmed = neverArmed && r.neverArmed != false
        record = r
        if news || now - written >= Self.interval || now < written { write(now) }
    }

    /// The row for the log; nil when guard mode ended before it was armed, because then nothing was guarded. A run that
    /// could not be armed because nothing was measured does get its row.
    public func end(at now: TimeInterval, _ how: GuardRun.End) -> HomeEvent? {
        guard let r = record else { return nil }
        record = nil
        if how != .user { interruption = GuardInterruption(at: now, cause: how) }
        defaults.removeObject(forKey: Self.recordKey)
        return Self.event(r, until: now, how)
    }

    public func dismiss() { interruption = nil }

    private static func event(_ r: Record, until end: TimeInterval, _ how: GuardRun.End) -> HomeEvent? {
        r.armed.map { HomeEvent(id: r.id, start: $0, end: max($0, end), sensors: [], certain: true, duringGuard: true,
                                note: .guardRun(GuardRun(end: how, blind: r.blind, neverArmed: r.neverArmed == true ? true : nil))) }
    }
    private func write(_ now: TimeInterval) { written = now; store(record, Self.recordKey) }
    private func store<T: Encodable>(_ value: T?, _ key: String) {
        if let value, let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) } else { defaults.removeObject(forKey: key) }
    }
    private func load<T: Decodable>(_ key: String) -> T? { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
}
