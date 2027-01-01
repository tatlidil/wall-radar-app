import Foundation
import Combine

/// One stretch in which a cat or a dog was heard or seen.
public struct PetMoment: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    /// `.cat` or `.dog`.
    public var subject: Subject
    public var source: NamedSubject.Source
    /// Calendar time, seconds since reference date.
    public var first: TimeInterval
    public var last: TimeInterval
    /// Separate sounds or appearances in it, not sensor values.
    public var count: Int
    /// Only from a camera, which stands in a room. A sound through a wall names none.
    public var roomName: String?
    public var simulated: Bool
    /// What the user said about this row in the log.
    public var label: TrialLabel?
    public init(id: UUID = UUID(), subject: Subject, source: NamedSubject.Source, first: TimeInterval, last: TimeInterval,
                count: Int = 1, roomName: String? = nil, simulated: Bool = false) {
        self.id = id; self.subject = subject; self.source = source; self.first = first; self.last = max(first, last)
        self.count = max(count, 1); self.roomName = source == .camera ? roomName : nil; self.simulated = simulated
    }
    public var duration: TimeInterval { last - first }
    /// "Kedi (kamera)", "Köpek sesi"
    public var title: String { NamedSubject(subject, source).title }
}

/// When the pet was last heard or seen. Has nothing to do with movement: a cat asleep in front of the camera is seen.
///
/// The values are always up to date, but the object publishes only for a new moment, a new count or a new room, not while a pet
/// simply stays in view. Draw ages ("2 dk önce") in a TimelineView.
@MainActor public final class PetJournal: ObservableObject {
    /// Repeats inside this time belong to the same moment.
    public static let grouping: TimeInterval = 60
    /// Values that follow each other this closely are one and the same sound or appearance.
    static let continued: TimeInterval = 6

    /// Newest first.
    public private(set) var moments: [PetMoment] = []
    @Published public private(set) var problem: Phrase?
    public var canDismissProblem: Bool { store.canDismissProblem }
    public let cap: Int
    private let isDemo: Bool
    private let store: RowStore<PetMoment>

    /// `isDemo` keeps everything in memory and takes simulated values only; a live journal refuses those.
    public init(url: URL?, cap: Int = 500, isDemo: Bool = false) {
        self.cap = max(cap, 1); self.isDemo = isDemo
        store = RowStore(url: isDemo ? nil : url, name: Phrase("Evcil hayvan kayıtları", "The pet records"))
        moments = Array(store.load().prefix(self.cap))
        problem = store.problem
        store.changed = { [weak self] in self?.problem = $0 }
    }

    public static var defaultURL: URL { .applicationSupportDirectory.appending(path: "evcil.json") }

    /// Give it every Evidence. A camera counts whether or not the pet moves or could be placed, a sound by its recogniser.
    /// People, and values too weak to name anybody, are ignored.
    @discardableResult
    public func note(_ e: Evidence, roomName: (UUID) -> String? = { _ in nil }) -> PetMoment? {
        guard let subject = e.subject else { return nil }
        let source: NamedSubject.Source
        switch e.kind {
        // Seen but not placed comes with less confidence, about the place.
        case .camera where e.confidence >= (e.motionMeasured ? 0.5 : 0.35): source = .camera
        // The confidence is about the wall, the voice has passed its own limit already.
        case .contact: source = .sound
        default: return nil
        }
        return add(subject, source, at: e.time, room: e.roomID.flatMap(roomName), simulated: e.simulated, isStream: true)
    }

    /// One recognised sound, or one sighting: each call counts. For sources that report every sound once.
    @discardableResult
    public func note(_ subject: Subject, _ source: NamedSubject.Source, at time: TimeInterval, roomName: String? = nil,
                     simulated: Bool = false) -> PetMoment? {
        add(subject, source, at: time, room: roomName, simulated: simulated, isStream: false)
    }

    /// What the user called a false alarm is no longer an answer.
    public func last(subject: Subject? = nil, source: NamedSubject.Source? = nil) -> PetMoment? {
        moments.filter { $0.label != .falseAlarm && (subject == nil || $0.subject == subject) && (source == nil || $0.source == source) }.max { $0.last < $1.last }
    }

    /// The user's answer to a row; nil takes it back.
    public func setLabel(_ label: TrialLabel?, for id: UUID) {
        guard let i = moments.firstIndex(where: { $0.id == id }), moments[i].label != label else { return }
        objectWillChange.send()
        moments[i].label = label
        store.put(moments)
    }

    /// Returns when everything is on disk. For entering the background and the end of guard mode.
    public func save() { store.flush() }
    public func dismissReadProblem() { store.dismissReadProblem() }
    public func deleteAll() {
        objectWillChange.send()
        moments = []; store.deleteAll()
    }

    private func add(_ subject: Subject, _ source: NamedSubject.Source, at time: TimeInterval, room: String?, simulated: Bool,
                     isStream: Bool) -> PetMoment? {
        guard subject != .person, time.isFinite, simulated == isDemo else { return nil }
        let room = source == .camera ? room : nil
        let index = moments.firstIndex {
            $0.subject == subject && $0.source == source && $0.label != .falseAlarm && ($0.roomName == room || $0.roomName == nil || room == nil)
                && time - $0.last <= Self.grouping && time >= $0.first - 1
        }
        guard let index else {
            objectWillChange.send()
            let m = PetMoment(subject: subject, source: source, first: time, last: time, roomName: room, simulated: simulated)
            moments.insert(m, at: 0)
            if moments.count > cap { moments.removeLast(moments.count - cap) }
            store.put(moments, now: time)
            return m
        }
        var m = moments[index]
        let isRepeat = !isStream || time - m.last > Self.continued
        if isRepeat { m.count += 1 }
        m.last = max(m.last, time); m.roomName = m.roomName ?? room
        guard m != moments[index] else { return m }
        if isRepeat || m.roomName != moments[index].roomName { objectWillChange.send() }
        moments[index] = m
        store.put(moments, now: time, interval: 10)
        return m
    }
}

/// One row of Günlük: a movement or guard event, or a moment with a pet.
public enum DiaryEntry: Identifiable, Equatable, Sendable {
    case event(HomeEvent), pet(PetMoment)

    public enum Filter: String, CaseIterable, Identifiable, Sendable {
        case all, pets, movement, guardMode
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .all: L("Hepsi", "All")
            case .pets: L("Evcil hayvan", "Pets")
            case .movement: L("Hareket", "Movement")
            case .guardMode: L("Nöbet", "Guard")
            }
        }
    }

    public var id: UUID { switch self { case .event(let e): e.id; case .pet(let m): m.id } }
    public var start: TimeInterval { switch self { case .event(let e): e.start; case .pet(let m): m.first } }
    public var end: TimeInterval { switch self { case .event(let e): e.end; case .pet(let m): m.last } }

    public var label: TrialLabel? { switch self { case .event(let e): e.label; case .pet(let m): m.label } }

    private func belongs(to filter: Filter) -> Bool {
        switch (filter, self) {
        case (.all, _), (.pets, .pet): true
        case (.pets, .event(let e)): e.subjects.contains { $0.subject != .person }
        case (.movement, .event(let e)): e.note == nil
        case (.guardMode, .event(let e)): e.duringGuard || e.note != nil
        case (_, .pet): false
        }
    }

    /// Newest first.
    public static func list(_ events: [HomeEvent], _ moments: [PetMoment], _ filter: Filter = .all) -> [DiaryEntry] {
        (events.map(DiaryEntry.event) + moments.map(DiaryEntry.pet)).filter { $0.belongs(to: filter) }.sorted { $0.start > $1.start }
    }
}
