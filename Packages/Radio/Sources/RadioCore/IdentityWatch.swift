import Foundation

/// One of the user's devices has very likely come back under a new identifier.
public struct Renewal: Sendable, Equatable {
    public var old: UUID
    public var new: UUID
    /// dBm
    public var level: Int
    public init(old: UUID, new: UUID, level: Int) { self.old = old; self.new = new; self.level = level }
}

/// Devices with private addresses change them, often every 15 minutes, and iOS then shows them as new ones unless they are
/// paired. The name stays, so a device that falls silent while exactly one of the same name and strength starts is
/// taken for the same one. Whenever that is less clear, the user is asked. Sees only packets that carry the name of an own device.
struct IdentityWatch {
    enum Finding: Equatable { case same(Renewal), ask(Renewal) }

    private struct Voice {
        var name: String
        let first: TimeInterval
        var last: TimeInterval
        var count = 0
        /// Newest last, a few seconds' worth: all three channels.
        var levels: [Double] = []
        var level: Int { Int(Stats.median(levels).rounded()) }
        var rate: Double { Double(count) / max(last - first, 1) }
    }
    private var own: [RadioEmitter] = []
    private var voices: [UUID: Voice] = [:]
    /// Own devices for which the user said no. Not asked again in this run.
    private var refused: Set<UUID> = []
    private var since: TimeInterval?

    // Design choices, checked with the simulator only.
    /// The new identifier starts this soon after the old one's last packet.
    private let handover: TimeInterval = 15
    private let sameLevel = 7
    /// An own device not heard at all since the start: only then look for a namesake.
    private let absent: TimeInterval = 15

    mutating func setOwn(_ emitters: [RadioEmitter]) {
        own = emitters
        let names = Set(emitters.map(\.advertisedName)), ids = Set(emitters.map(\.id))
        voices = voices.filter { ids.contains($0.key) || names.contains($0.value.name) }
        refused.formIntersection(ids)
    }
    mutating func refuse(_ old: UUID) { refused.insert(old) }
    /// A break in listening: nobody knows what happened meanwhile.
    mutating func restart() { voices.removeAll(); since = nil }

    mutating func ingest(id: UUID, name: String?, rssi: Int, time: TimeInterval) {
        guard RadioSample.isValid(rssi) else { return }
        let mine = own.first { $0.id == id }
        guard let name = mine?.advertisedName ?? name?.trimmingCharacters(in: .whitespacesAndNewlines),
              mine != nil || own.contains(where: { $0.advertisedName == name }) else { return }
        var v = voices[id] ?? Voice(name: name, first: time, last: time)
        v.last = max(v.last, time); v.count += 1
        v.levels.append(Double(rssi))
        if v.levels.count > 40 { v.levels.removeFirst() }
        voices[id] = v
    }

    mutating func check(_ now: TimeInterval) -> Finding? {
        if since == nil { since = now }
        let ids = Set(own.map(\.id))
        voices = voices.filter { ids.contains($0.key) || now - $0.value.last < 60 }
        for e in own {
            let before = voices[e.id]
            let silent = before.map { now - $0.last > max(5, 8 / $0.rate) } ?? (now - since! > absent)
            guard silent else { continue }
            let namesakes = voices.filter { !ids.contains($0.key) && $0.value.name == e.advertisedName && now - $0.value.last < 5 }
            // One that was already there while the old identifier was still heard is another device.
            let new = namesakes.filter { $0.value.first > (before?.last ?? -.infinity) - 1 && $0.value.count >= 5 && now - $0.value.first >= 3 }
            let twins = own.filter { $0.id != e.id && $0.advertisedName == e.advertisedName }
            guard let (id, v) = new.max(by: { ($0.value.level, $0.key.uuidString) < ($1.value.level, $1.key.uuidString) }) else { continue }
            let r = Renewal(old: e.id, new: id, level: v.level)
            let isOnlyOne = namesakes.count == 1 && twins.allSatisfy { voices[$0.id].map { now - $0.last < 5 } ?? false }
            let known: Int? = if let before { before.count >= 10 && v.first - before.last < handover ? before.level : nil }
                else { e.renewals > 0 ? e.lastLevel : nil }
            if isOnlyOne, let known, abs(known - v.level) <= sameLevel { return .same(r) }
            if !refused.contains(e.id) { return .ask(r) }
        }
        return nil
    }
}
