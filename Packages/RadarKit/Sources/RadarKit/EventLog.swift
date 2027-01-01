import Foundation
import Combine

/// A named living thing in the log, always with the measurement that supports the name.
public struct NamedSubject: Codable, Sendable, Hashable {
    public enum Source: String, Codable, Sendable { case camera, sound }
    public var subject: Subject
    public var source: Source
    public init(_ subject: Subject, _ source: Source) { self.subject = subject; self.source = source }

    /// Vibration, radio and sonar can never name anyone. A contact microphone may name a cat or a dog by its
    /// voice, but never a person.
    public init?(_ e: Evidence) {
        guard let subject = e.subject, e.confidence >= 0.5 else { return nil }
        switch (e.kind, subject) {
        case (.camera, _): self.init(subject, .camera)
        case (.contact, .cat), (.contact, .dog): self.init(subject, .sound)
        default: return nil
        }
    }
    public var title: String { source == .camera ? L("\(subject.title) (kamera)", "\(subject.title) (camera)") : L("\(subject.title) sesi", "\(subject.title) sound") }
}

/// One burst of motion, or something guard mode has to report about itself.
public struct HomeEvent: Codable, Sendable, Identifiable, Equatable {
    /// Rows that are not motion seen by the sensors.
    public enum Note: Codable, Sendable, Hashable {
        /// This phone was moved while it guarded, measured by its accelerometer.
        case phoneMoved
        /// Guard mode ran from `start` to `end`.
        case guardRun(GuardRun)
        /// From `start` to `end` guard mode could not listen.
        case gap
    }
    public var id: UUID
    public var start: TimeInterval
    public var end: TimeInterval
    public var sensors: [SensorKind]
    public var roomID: UUID?
    /// Name at the time of the event, so the log stays readable after a new scan.
    public var roomName: String?
    public var subjects: [NamedSubject]
    /// False when fusion never got past "Emin değilim".
    public var certain: Bool
    public var duringGuard: Bool
    /// nil for motion. Missing in logs written by older versions.
    public var note: Note?
    /// What the user said about this row in the log. Missing in logs written by older versions.
    public var label: TrialLabel?
    public var duration: TimeInterval { max(0, end - start) }

    public init(id: UUID = UUID(), start: TimeInterval, end: TimeInterval, sensors: [SensorKind], roomID: UUID? = nil,
                roomName: String? = nil, subjects: [NamedSubject] = [], certain: Bool, duringGuard: Bool = false, note: Note? = nil, label: TrialLabel? = nil) {
        self.id = id; self.start = start; self.end = end; self.sensors = sensors; self.roomID = roomID
        self.roomName = roomName; self.subjects = subjects; self.certain = certain; self.duringGuard = duringGuard
        self.note = note; self.label = label
    }
}

/// Turns the stream of fused readings into events. Pure.
public struct EventGrouper: Sendable {
    public struct Config: Sendable {
        /// Motion after a pause shorter than this belongs to the same event.
        public var gap: TimeInterval = 20
        /// A mere hint must last this long to be written down.
        public var hintDuration: TimeInterval = 4
        /// A named subject heard or seen this long before the event still belongs to it.
        public var subjectMemory: TimeInterval = 10
        public init() {}
    }
    public let config: Config
    /// The open event, nil when nothing is going on.
    public private(set) var current: HomeEvent?
    private var hintSince: TimeInterval?
    private var recent: [NamedSubject: TimeInterval] = [:]

    public init(config: Config = Config()) { self.config = config }

    public mutating func note(_ e: Evidence) {
        guard let named = NamedSubject(e) else { return }
        recent[named] = e.time
        if var c = current, e.time >= c.start, !c.subjects.contains(named) { c.subjects.append(named); current = c }
    }

    /// Returns the event if it was opened, changed or closed by this reading.
    public mutating func update(_ r: FusedReading, at now: TimeInterval, guarding: Bool = false,
                                roomName: (UUID) -> String? = { _ in nil }) -> HomeEvent? {
        if let c = current, now < c.end - 5 {
            // The phone's clock was set back. The event ends where it was; what goes on starts a new one.
            recent = [:]; hintSince = nil; current = nil
            return c
        }
        recent = recent.filter { now - $0.value <= config.subjectMemory }
        let hinting = r.status == .unsure && r.hintsMotion
        hintSince = hinting ? min(hintSince ?? now, now) : nil
        let active = r.status == .motion || (hinting && (current != nil || now - (hintSince ?? now) >= config.hintDuration))

        if active {
            if var c = current, now - c.end <= config.gap {
                c.end = now
                merge(r, into: &c, guarding: guarding, roomName: roomName)
                current = c
                return c
            }
            var e = HomeEvent(start: r.status == .motion ? min(r.since, now) : (hintSince ?? now), end: now,
                              sensors: [], subjects: recent.keys.sorted { ($0.subject.rawValue, $0.source.rawValue) < ($1.subject.rawValue, $1.source.rawValue) }, certain: false)
            merge(r, into: &e, guarding: guarding, roomName: roomName)
            current = e
            return e
        }
        if let c = current, now - c.end > config.gap { current = nil; return c }
        return nil
    }

    /// Close the open event, e.g. when measuring stops.
    public mutating func finish() -> HomeEvent? {
        defer { current = nil; hintSince = nil; recent = [:] }
        return current
    }

    private func merge(_ r: FusedReading, into e: inout HomeEvent, guarding: Bool, roomName: (UUID) -> String?) {
        for k in r.agreeing where !e.sensors.contains(k) { e.sensors.append(k) }
        if r.status == .motion { e.certain = true }
        if guarding { e.duringGuard = true }
        // The first room wins; later rooms would rewrite where it started.
        if e.roomID == nil, let id = r.roomIDs.first { e.roomID = id; e.roomName = roomName(id) }
    }
}

/// The event log on disk. Small JSON file, newest first, capped. Stays on this phone. Written in the background.
@MainActor public final class EventLog: ObservableObject {
    @Published public private(set) var events: [HomeEvent] = []
    /// Reason when events cannot be written or old ones could not be read. What could not be written is tried again by itself;
    /// a reading problem stays until `dismissReadProblem()`.
    @Published public private(set) var problem: Phrase?
    /// `problem` is about old rows: show it with a "Gördüm" button.
    public var canDismissProblem: Bool { store.canDismissProblem }
    public let cap: Int
    private let store: RowStore<HomeEvent>

    /// `url` nil keeps everything in memory, used by demo mode so that scripted events never reach the real log.
    public convenience init(url: URL?, cap: Int = 500) { self.init(url: url, cap: cap, retry: 30) }
    init(url: URL?, cap: Int = 500, retry: TimeInterval) {
        self.cap = max(cap, 1)
        store = RowStore(url: url, name: Phrase("Günlük", "The log"), retry: retry)
        events = Array(store.load().prefix(self.cap))
        problem = store.problem
        store.changed = { [weak self] in self?.problem = $0 }
    }

    public static var defaultURL: URL { .applicationSupportDirectory.appending(path: "gunluk.json") }

    /// Insert or update by id. An event that is still growing is written at most every `interval` seconds.
    public func upsert(_ e: HomeEvent, now: TimeInterval, interval: TimeInterval = 10) {
        if let i = events.firstIndex(where: { $0.id == e.id }) {
            // The grouper does not know what the user said about the row meanwhile.
            var e = e
            e.label = e.label ?? events[i].label
            guard events[i] != e else { return }
            events[i] = e
            store.put(events, now: now, interval: interval)
        } else {
            events.insert(e, at: 0)
            if events.count > cap { events.removeLast(events.count - cap) }
            store.put(events, now: now)
        }
    }

    /// The user's answer to a row; nil takes it back.
    public func setLabel(_ label: TrialLabel?, for id: UUID) {
        guard let i = events.firstIndex(where: { $0.id == id }), events[i].label != label else { return }
        events[i].label = label
        store.put(events)
    }

    /// Returns when everything is on disk. For entering the background and the end of guard mode.
    public func save() { store.flush() }

    /// For tests: waits for what is being written, starts nothing.
    func settle() { store.settle() }

    /// Writes a test file and looks at the free space, before guard mode promises to write events down. nil = fine.
    public func checkCanSave() async -> Phrase? { await store.checkCanSave() }

    /// The user has read that old rows were lost.
    public func dismissReadProblem() { store.dismissReadProblem() }

    /// Also removes the damaged files that were set aside.
    public func deleteAll() { events = []; store.deleteAll() }
}
