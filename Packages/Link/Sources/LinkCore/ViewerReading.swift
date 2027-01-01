import Foundation
import simd
import RadarKit

/// Turns what came over the link into what the viewer may claim. Kept free of UI so the honesty rules are testable.
public enum ViewerReading {
    /// Without a new frame for this long the picture is no longer live.
    public static let staleAfter: TimeInterval = 1.5
    /// A subject not measured for this long is taken off the screen.
    public static let subjectLifetime: TimeInterval = 1.0

    /// - Parameter frameAge: seconds since the newest frame was captured, nil if there was none.
    /// - Parameter refusedSaved: the code that was refused is a saved one that worked before.
    public static func state(phase: LinkViewer.Phase?, status: NodeStatus?, frameAge: TimeInterval?, refusedSaved: Bool = false) -> SensorState {
        switch phase {
        case nil: return .paused(Phrase("Oda telefonu aranıyor", "Looking for the room phone"))
        case .connecting: return .paused(Phrase("Oda telefonuna bağlanıyor", "Connecting to the room phone"))
        case .retrying(.goodbye(.stopped)): return .paused(Phrase("Oda telefonu durduruldu", "The room phone was stopped"))
        case .retrying(.goodbye(.busy)): return .paused(Phrase("Oda telefonuna başka bir telefon bağlı", "Another phone is connected to the room phone"))
        case .retrying(.localNetworkDenied): return .unavailable(networkDenied)
        case .retrying: return .paused(Phrase("Bağlantı koptu, yeniden deneniyor", "Connection lost, trying again"))
        case .wrongCode:
            return .paused(refusedSaved ? Phrase("Oda telefonu bu kodu tanımadı", "The room phone did not accept this code")
                                        : Phrase("Kod tutmadı, yeniden gir", "Wrong code, enter it again"))
        case .refused: return .unavailable(otherVersion)
        case .connected: break
        }
        guard let status else { return .paused(Phrase("Oda telefonundan bilgi bekleniyor", "Waiting for the room phone")) }
        switch status.camera {
        case .starting: return .paused(Phrase("Oda telefonunun kamerası açılıyor", "The room phone’s camera is starting"))
        case .interrupted: return .paused(Phrase("Oda telefonunun kamerası durdu", "The room phone’s camera has stopped"))
        case .tooHot: return .paused(Phrase("Oda telefonu çok ısındı, soğuyunca sürer", "The room phone is too hot. It goes on when it has cooled down"))
        case .denied: return .paused(Phrase("Oda telefonunda kamera izni yok", "The room phone may not use its camera"))
        case .unsupported: return .unavailable(Phrase("Bu oda telefonu desteklenmiyor", "This room phone is not supported"))
        case .failed: return .paused(Phrase("Oda telefonunun kamerası çalışmıyor", "The room phone’s camera does not work"))
        case .running: break
        }
        if status.light == .dark { return .paused(Phrase("Oda karanlık, kamera göremiyor", "The room is dark, the camera cannot see")) }
        guard let frameAge, frameAge <= staleAfter else {
            return .paused(Phrase("Oda telefonundan yeni görüntü bilgisi gelmiyor", "Nothing new from the room phone’s camera"))
        }
        return .running
    }

    public static let networkDenied = Phrase("Ayarlar’dan Yerel Ağ iznini aç", "Allow Local Network in Settings")
    public static let otherVersion = Phrase("İki telefondaki uygulama sürümü farklı. İkisinde de uygulamayı güncelle",
                                            "The two phones have different app versions. Update the app on both")

    /// Drops subjects that were measured too long ago.
    public static func fresh(_ frame: SubjectFrame, now: TimeInterval) -> SubjectFrame {
        var frame = frame
        frame.subjects.removeAll { now - $0.tracked.time > subjectLifetime }
        return frame
    }

    public static func distance(_ item: PlacedSubject, in frame: SubjectFrame) -> Float {
        let p = item.tracked.position, c = frame.cameraPosition
        return simd_distance(SIMD2(p.x, p.z), SIMD2(c.x, c.z))
    }

    /// Metres to the right of and ahead of the room phone, as seen from it.
    public static func relative(_ item: PlacedSubject, in frame: SubjectFrame) -> SIMD2<Float> {
        let d = SIMD2(item.tracked.position.x - frame.cameraPosition.x, item.tracked.position.z - frame.cameraPosition.z), ahead = frame.cameraHeading
        return SIMD2(simd_dot(d, SIMD2(-ahead.y, ahead.x)), simd_dot(d, ahead))
    }

    /// "2 kişi, 1 kedi" · "2 people, 1 cat". Counts everything the camera sees, placed or not.
    public static func summary(_ frame: SubjectFrame) -> String {
        let all = frame.subjects.map(\.tracked.subject) + frame.unplaced.map(\.subject)
        let parts = [Subject.person, .cat, .dog].compactMap { kind in
            let n = all.filter { $0 == kind }.count
            return n > 0 ? count(n, kind) : nil
        }
        return parts.isEmpty ? L("Görünen yok", "Nobody in view") : parts.joined(separator: ", ")
    }
    private static func count(_ n: Int, _ kind: Subject) -> String {
        switch kind {
        case .person: L("\(n) kişi", Words.count(n, "person", "people"))
        case .cat: L("\(n) kedi", Words.count(n, "cat"))
        case .dog: L("\(n) köpek", Words.count(n, "dog"))
        }
    }

    public static func metres(_ value: Float) -> String { Words.number(Double(value)) + " m" }

    /// What the camera supports saying right now. Empty when it cannot say anything, in particular in the dark:
    /// "not seen" must never read as "nobody there".
    /// - Parameter steady: kinds of subjects seen long enough to be believed without a place, from `SightingMemory`.
    public static func evidence(for frame: SubjectFrame, status: NodeStatus, now: TimeInterval, roomID: UUID?,
                                steady: Set<Subject> = Set(Subject.allCases)) -> [Evidence] {
        guard status.camera == .running, now - frame.time <= staleAfter else { return [] }
        let frame = fresh(frame, now: now)
        // Detections in poor light count for less.
        let light: Double = switch status.light { case .ok: 1; case .dim: 0.6; case .dark: 0.3 }
        let believed = frame.unplaced.filter { steady.contains($0.subject) }
        let unplaced = (believed.filter { $0.subject != .person } + believed.filter { $0.subject == .person }).prefix(2)
        // Exactly 0.5 is "seen, standing still". Where no movement could be measured the number means nothing, and says so.
        var placed = frame.subjects.map { item in
            let certainty = Double(item.tracked.confidence) * light
            return Evidence(kind: .camera, time: item.tracked.time, motion: 0.5 + 0.5 * min(Double(item.speed ?? 0), 1),
                            confidence: isKnownPet(item, status) ? max(certainty, petConfidence) : certainty,
                            detail: Phrase { let t = item.tracked.subject.title, d = metres(distance(item, in: frame))
                                return L("\(t), oda telefonuna \(d)", "\(t), \(d) from the room phone") },
                            roomID: roomID, subject: item.tracked.subject, motionMeasured: item.movement != .unknown, quietConfidence: certainty)
        }
        // With a crowd in view, those left out are the ones known to stand still, but never the last cat or dog.
        let room = 4 - unplaced.count
        if placed.count > room {
            placed.sort { ($0.motion, $0.motionMeasured ? 0 : 1) > ($1.motion, $1.motionMeasured ? 0 : 1) }
            let kept = placed.prefix(room)
            placed = kept + [Subject.cat, .dog].compactMap { pet in
                kept.contains { $0.subject == pet } ? nil : placed.first { $0.subject == pet }
            }
        }
        var result = placed
        result += unplaced.map { item in
            Evidence(kind: .camera, time: frame.time, motion: 0.5,
                     confidence: item.subject != .person && status.light != .dark ? max(0.4 * light, unplacedPetConfidence) : 0.4 * light,
                     detail: Phrase { let t = item.subject.title; return L("\(t) görünüyor, yeri ölçülemedi", "\(t) in view, place not measured") },
                     roomID: roomID, subject: item.subject, motionMeasured: false)
        }
        // Somebody was glimpsed but is not believed yet: neither seen nor nobody.
        if result.isEmpty, frame.unplaced.isEmpty, status.light != .dark {
            result = [Evidence(kind: .camera, time: frame.time, motion: 0, confidence: 0.5 * light,
                               detail: Phrase("Kameranın gördüğü yerde kimse yok", "Nobody where the camera looks"), roomID: roomID)]
        }
        return result
    }

    /// What `PetJournal` asks for before it names a pet: with a place, and without one. Poor light or a guessed floor make
    /// place and movement doubtful, but the cat that was recognised is still a cat. Below what fusion needs for "Hareket var".
    private static let petConfidence = 0.5, unplacedPetConfidence = 0.36

    private static func isKnownPet(_ item: PlacedSubject, _ status: NodeStatus) -> Bool {
        guard item.tracked.subject != .person, status.light != .dark else { return false }
        let floor = status.floor == .found ? 1 : NodePolicy.guessedFloorWeight
        // The room phone reports an animal from 0.5 on; the rest is rounding.
        return item.tracked.confidence / floor > 0.48
    }
}

/// A subject without a place has not been checked by the tracker. One wrong image must not become "the cat was seen", so
/// its kind has to be there in most images of the last moments, placed or not.
public struct SightingMemory: Sendable {
    static let span: TimeInterval = 1.5
    private var images: [(time: TimeInterval, kinds: Set<Subject>)] = []
    public init() {}

    public mutating func add(_ frame: SubjectFrame) {
        // The clock of the room phone was set, or it was silent for a while.
        if let last = images.last, frame.time < last.time || frame.time - last.time > Self.span { images = [] }
        images.append((frame.time, Set(frame.subjects.map(\.tracked.subject) + frame.unplaced.map(\.subject))))
        images.removeAll { frame.time - $0.time > Self.span }
    }

    public var steady: Set<Subject> {
        guard let first = images.first, let last = images.last, images.count >= 4, last.time - first.time >= Self.span / 2 else { return [] }
        return Set(Subject.allCases.filter { kind in images.count { $0.kinds.contains(kind) } * 10 >= images.count * 6 })
    }
}
