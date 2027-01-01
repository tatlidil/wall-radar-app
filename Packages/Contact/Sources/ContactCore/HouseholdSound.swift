import Foundation
import RadarKit

/// The only sound classes this app knows. Anything else the classifier can recognise, speech above all,
/// has no case here, so it cannot be shown, logged or stored.
public enum HouseholdSound: String, CaseIterable, Sendable {
    // Specific classes come before the general one of the same family.
    case catMeow = "cat_meow", catPurr = "cat_purr", cat
    case dogBark = "dog_bark", dogBowWow = "dog_bow_wow", dogGrowl = "dog_growl", dogHowl = "dog_howl", dogWhimper = "dog_whimper", dog
    case personRunning = "person_running", personWalking = "person_walking"
    case doorSlam = "door_slam", doorSliding = "door_sliding", doorBell = "door_bell", door
    case knock, thump = "thump_thud"
    case glassBreaking = "glass_breaking", glassClink = "glass_clink"
    case alarmClock = "alarm_clock", smokeDetector = "smoke_detector", snoring

    public enum Family: Sendable { case cat, dog, steps, door, impact, glass, alarmClock, smoke, snoring }

    public var family: Family {
        switch self {
        case .cat, .catMeow, .catPurr: .cat
        case .dog, .dogBark, .dogBowWow, .dogGrowl, .dogHowl, .dogWhimper: .dog
        case .personWalking, .personRunning: .steps
        case .door, .doorSlam, .doorSliding, .doorBell: .door
        case .knock, .thump: .impact
        case .glassBreaking, .glassClink: .glass
        case .alarmClock: .alarmClock
        case .smokeDetector: .smoke
        case .snoring: .snoring
        }
    }

    public var title: String {
        switch self {
        case .cat: L("Kedi sesi", "Cat")
        case .catMeow: L("Miyavlama", "Meow")
        case .catPurr: L("Kedi mırlaması", "Cat purring")
        case .dog: L("Köpek sesi", "Dog")
        case .dogBark, .dogBowWow: L("Köpek havlaması", "Dog barking")
        case .dogGrowl: L("Köpek hırlaması", "Dog growling")
        case .dogHowl: L("Köpek uluması", "Dog howling")
        case .dogWhimper: L("Köpek inlemesi", "Dog whimpering")
        case .personWalking: L("Yürüme sesi", "Walking")
        case .personRunning: L("Koşma sesi", "Running")
        case .door: L("Kapı sesi", "Door")
        case .doorSlam: L("Kapı çarpması", "Door slam")
        case .doorSliding: L("Sürgülü kapı sesi", "Sliding door")
        case .doorBell: L("Kapı zili", "Doorbell")
        case .knock: L("Tıklatma", "Knocking")
        case .thump: L("Güm sesi", "Thump")
        case .glassBreaking: L("Cam kırılması", "Breaking glass")
        case .glassClink: L("Cam tıngırtısı", "Clinking glass")
        case .alarmClock: L("Çalar saat", "Alarm clock")
        case .smokeDetector: L("Duman alarmı sesi", "Smoke alarm")
        case .snoring: L("Horlama", "Snoring")
        }
    }

    /// A cat or a dog by its voice; a sound never names a person.
    public var subject: Subject? { switch family { case .cat: .cat; case .dog: .dog; default: nil } }

    /// Classifier score needed before a sound is reported. A cut-off, not an accuracy.
    static let minimumScore = 0.6

    /// Picks at most one sound per family. `score` is asked about allowed classes only,
    /// so the caller never even looks up the others.
    public static func recognised(score: (HouseholdSound) -> Double?) -> [HouseholdSound] {
        var best: [(sound: HouseholdSound, score: Double)] = []
        for sound in allCases {
            guard let s = score(sound), s >= minimumScore else { continue }
            // allCases lists the specific class first, so "cat" never replaces "cat_meow".
            if let i = best.firstIndex(where: { $0.sound.family == sound.family }) {
                let general: Set<HouseholdSound> = [.cat, .dog, .door]
                if s > best[i].score, !general.contains(sound) { best[i] = (sound, s) }
            } else { best.append((sound, s)) }
        }
        return best.map(\.sound)
    }
}

/// Recent sounds, in memory only. Made-up ones and real ones are never in the same list.
public struct HouseholdSoundLog: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Identifiable {
        public let id: Int
        public var sound: HouseholdSound
        public var first: Date
        public var last: Date
    }
    /// Repeats inside this time extend the entry instead of adding a row.
    static let merge: TimeInterval = 15
    static let limit = 20
    /// Newest first.
    public private(set) var entries: [Entry] = []
    private var nextID = 0
    /// Whether this list belongs to the demo. Every change empties it, in both directions.
    public var isDemo: Bool { didSet { if isDemo != oldValue { entries = [] } } }
    public init(isDemo: Bool = false) { self.isDemo = isDemo }

    /// - Returns: false if this only continues a sound that was already going on, or does not belong in this list.
    @discardableResult
    public mutating func add(_ sound: HouseholdSound, at date: Date, simulated: Bool = false) -> Bool {
        guard simulated == isDemo else { return false }
        // One bark shows up in several results, about 0.8 s apart.
        let isNew = !entries.contains { $0.sound.family == sound.family && date.timeIntervalSince($0.last) < 2 }
        defer { insert(sound, at: date) }
        return isNew
    }

    private mutating func insert(_ sound: HouseholdSound, at date: Date) {
        if let i = entries.firstIndex(where: { $0.sound == sound }), date.timeIntervalSince(entries[i].last) < Self.merge {
            var e = entries.remove(at: i)
            e.last = date
            entries.insert(e, at: 0)
        } else {
            entries.insert(Entry(id: nextID, sound: sound, first: date, last: date), at: 0)
            nextID += 1
            if entries.count > Self.limit { entries.removeLast() }
        }
    }

    public func latest(within seconds: TimeInterval, of date: Date) -> HouseholdSound? {
        entries.first { date.timeIntervalSince($0.last) < seconds }?.sound
    }
}
