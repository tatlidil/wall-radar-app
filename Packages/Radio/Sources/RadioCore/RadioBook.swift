import Foundation
import RadarKit

/// A device the user marked as own ("Bu benim"). Nothing about any other device is ever stored.
public struct RadioEmitter: Codable, Sendable, Identifiable, Hashable {
    /// CoreBluetooth's identifier for this device on this phone.
    public var id: UUID
    /// Name the device broadcasts.
    public var advertisedName: String
    /// Name the user gave it.
    public var label: String
    public var roomID: UUID?
    /// How often it came back under a new identifier. Such a device is followed by its name.
    public var renewals: Int
    /// Usual strength when that last happened, dBm. Tells it from a neighbour's device with the same name.
    public var lastLevel: Int?
    public init(id: UUID, advertisedName: String, label: String? = nil, roomID: UUID? = nil, renewals: Int = 0, lastLevel: Int? = nil) {
        self.id = id; self.advertisedName = advertisedName; self.label = label ?? advertisedName; self.roomID = roomID
        self.renewals = renewals; self.lastLevel = lastLevel
    }
    /// Version 0.1 stored the first four only.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id); advertisedName = try c.decode(String.self, forKey: .advertisedName)
        label = try c.decode(String.self, forKey: .label); roomID = try c.decodeIfPresent(UUID.self, forKey: .roomID)
        renewals = try c.decodeIfPresent(Int.self, forKey: .renewals) ?? 0; lastLevel = try c.decodeIfPresent(Int.self, forKey: .lastLevel)
    }
    public var title: String {
        let t = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? advertisedName : t
    }
}

/// Rooms and own devices, kept as JSON in UserDefaults.
public struct RadioBook: Codable, Sendable, Equatable {
    public private(set) var rooms: [Room] = []
    public private(set) var emitters: [RadioEmitter] = []
    public init() {}

    public func room(_ id: UUID?) -> Room? { id.flatMap { id in rooms.first { $0.id == id } } }
    public func emitter(_ id: UUID?) -> RadioEmitter? { id.flatMap { id in emitters.first { $0.id == id } } }

    /// Returns the existing room when the name is already used. Nil for an empty name.
    @discardableResult
    public mutating func addRoom(_ name: String) -> Room? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        // Turkish rules in both languages: a room keeps its name when the language changes.
        if let r = rooms.first(where: { $0.name.compare(n, options: .caseInsensitive, locale: Locale(identifier: "tr")) == .orderedSame }) { return r }
        let r = Room(name: n)
        rooms.append(r)
        return r
    }
    /// Takes over rooms that another module defined (the LiDAR scan). A room with the same name keeps its devices and gets
    /// the other module's id, so `Evidence.roomID` means the same room everywhere.
    public mutating func adopt(_ others: [Room]) {
        for o in others {
            if let i = rooms.firstIndex(where: { $0.id == o.id }) { rooms[i].name = o.name; continue }
            guard let same = addRoom(o.name) else { continue }
            if let i = rooms.firstIndex(where: { $0.id == same.id }) { rooms[i] = o }
            for i in emitters.indices where emitters[i].roomID == same.id { emitters[i].roomID = o.id }
        }
    }
    public mutating func renameRoom(_ id: UUID, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = rooms.firstIndex(where: { $0.id == id }) else { return }
        rooms[i].name = n
    }
    public mutating func removeRoom(_ id: UUID) {
        rooms.removeAll { $0.id == id }
        for i in emitters.indices where emitters[i].roomID == id { emitters[i].roomID = nil }
    }
    /// Adds or replaces.
    public mutating func save(_ e: RadioEmitter) {
        if let i = emitters.firstIndex(where: { $0.id == e.id }) { emitters[i] = e } else { emitters.append(e) }
    }
    public mutating func removeEmitter(_ id: UUID) { emitters.removeAll { $0.id == id } }
    /// The device came back under a new identifier; its name and room stay. False when it does not fit any more, for example
    /// because the user removed the device in the meantime.
    @discardableResult
    public mutating func renew(_ r: Renewal) -> Bool {
        guard let i = emitters.firstIndex(where: { $0.id == r.old }), emitter(r.new) == nil else { return false }
        emitters[i].id = r.new; emitters[i].renewals += 1; emitters[i].lastLevel = r.level
        return true
    }

    public static let defaultsKey = "radio.book.v1"
    public static func load(from d: UserDefaults = .standard) -> RadioBook {
        d.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode(RadioBook.self, from: $0) } ?? RadioBook()
    }
    public func store(in d: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.defaultsKey) }
    }
}
