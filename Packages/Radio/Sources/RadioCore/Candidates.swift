import Foundation

/// A nearby named device shown in the picker. Lives in memory only while the picker is open.
public struct RadioCandidate: Sendable, Identifiable, Equatable {
    public enum Note: String, Sendable { case weak, sparse, rotating, portable }
    public var id: UUID
    public var name: String
    /// Median of the last seconds, dBm.
    public var rssi: Int
    public var rate: Double
    /// Reason it is not suggested. Nil means suggested.
    public var note: Note?
    public var suggested: Bool { note == nil }
    /// Works badly or not at all; choosing it needs a second yes.
    public var isDoubtful: Bool { note == .sparse || note == .rotating }
}

/// Builds the picker list. Neighbours' devices are visible too, so only strong ones are suggested, and the choice stays
/// with the user.
public struct CandidateList: Sendable {
    private struct Entry { var name: String; var first: TimeInterval; var samples: [RadioSample] }
    private var entries: [UUID: Entry] = [:]
    /// Names whose identifier changed while we listened.
    public private(set) var rotating: Set<String>
    private let window: TimeInterval = 10, forget: TimeInterval = 20
    /// Design choice: weaker than this is as likely next door as at home.
    public var strong = -75
    /// - Parameter rotating: names already known to change their identifier.
    public init(rotating: Set<String> = []) { self.rotating = rotating }

    public mutating func ingest(id: UUID, name: String?, rssi: Int, time: TimeInterval) {
        guard RadioSample.isValid(rssi) else { return }
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
        if entries[id] == nil {
            // Same name, new identifier, and the old one has just gone silent.
            if entries.contains(where: { $0.value.name == name && time - ($0.value.samples.last?.time ?? 0) > 3 }) { rotating.insert(name) }
            entries[id] = Entry(name: name, first: time, samples: [])
        }
        entries[id]!.name = name
        entries[id]!.samples.append(RadioSample(time: time, rssi: Double(rssi)))
        if entries[id]!.samples.count > 200 { entries[id]!.samples.removeFirst(100) }
    }

    public mutating func list(now: TimeInterval) -> [RadioCandidate] {
        entries = entries.filter { now - ($0.value.samples.last?.time ?? 0) < forget }
        return entries.map { id, e in
            let recent = e.samples.filter { $0.time > now - window }.map(\.rssi)
            let level = Int(Stats.median(recent.isEmpty ? e.samples.suffix(5).map(\.rssi) : recent).rounded())
            let rate = Double(recent.count) / min(max(now - e.first, 2), window)
            let note: RadioCandidate.Note? = rotating.contains(e.name) ? .rotating : Self.portable(e.name) ? .portable
                : level < strong ? .weak : rate < 0.8 ? .sparse : nil
            return RadioCandidate(id: id, name: e.name, rssi: level, rate: rate, note: note)
        }
        // 5 dB steps, so rows do not jump under the finger.
        .sorted { ($0.suggested ? 0 : 1, -($0.rssi / 5), $0.name, $0.id.uuidString) < ($1.suggested ? 0 : 1, -($1.rssi / 5), $1.name, $1.id.uuidString) }
    }

    /// Things people carry make poor fixed transmitters.
    static func portable(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["iphone", "watch", "airpods", "ipad", "buds", "band", "telefon", "galaxy s", "headphone", "kulaklık"].contains { n.contains($0) }
    }
}
