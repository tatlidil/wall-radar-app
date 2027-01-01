import Foundation
import Combine

/// What came through one wall at one spot, tried out with knocks and a walk next door. A failed check is a normal result.
public struct WallCheck: Codable, Sendable, Identifiable, Equatable {
    public enum Verdict: String, Codable, Sendable, CaseIterable {
        /// Steps next door were felt.
        case good
        /// Only strong knocks, or only some of the steps, were felt.
        case weak
        /// Heard by the microphone, not felt.
        case soundOnly
        /// Neither.
        case deaf

        public var title: String {
            switch self {
            case .good: L("Adımlar hissediliyor", "Steps are felt")
            case .weak: L("Zayıf hissediliyor", "Weakly felt")
            case .soundOnly: L("Yalnız duyuluyor", "Only heard")
            case .deaf: L("Hiçbir şey ulaşmıyor", "Nothing gets through")
            }
        }
        /// What this means for the user, one sentence or two.
        public var meaning: String {
            switch self {
            case .good: L("Yan taraftaki adımlar bu noktadan telefona ulaştı.", "Steps next door reached the phone at this spot.")
            case .weak: L("Yalnız güçlü vuruşlar ya da adımların bir kısmı ulaştı. Hafif adımlar kaçabilir.",
                             "Only strong knocks or some of the steps got through. Light steps may be missed.")
            case .soundOnly: L("Adımlar duyuldu ama duvarda hissedilmedi. Ses tek başına kesin sonuç vermez.",
                               "Steps were heard but not felt in the wall. Sound alone gives no certain result.")
            case .deaf: L("Adımlar bu noktadan ulaşmadı. Burada sessizlik bir şey göstermez.",
                          "Steps did not get through at this spot. Silence here proves nothing.")
            }
        }
    }

    public var id: UUID
    public var date: Date
    /// The user's name for the spot.
    public var place: String
    public var tapsAsked: Int
    public var tapsFelt: Int
    public var tapsHeard: Int
    /// During the walk next door.
    public var stepsFelt: Int
    public var stepsHeard: Int
    /// While everybody stood still: impulses that came from something else.
    public var falseFelt: Int
    public var falseHeard: Int
    /// Vibration of the quiet wall, g rms.
    public var noise: Double
    /// Strongest vibration of the walk, g.
    public var peak: Double
    public var verdict: Verdict
    public var simulated: Bool

    /// The verdict comes from `judge`, so it can never disagree with the numbers.
    public init(id: UUID = UUID(), date: Date = .now, place: String, tapsAsked: Int = 3, tapsFelt: Int, tapsHeard: Int,
                stepsFelt: Int, stepsHeard: Int, falseFelt: Int, falseHeard: Int, noise: Double, peak: Double,
                walkSeconds: Double = 20, stillSeconds: Double = 20, simulated: Bool = false) {
        self.id = id; self.date = date; self.place = place.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tapsAsked = tapsAsked; self.tapsFelt = tapsFelt; self.tapsHeard = tapsHeard
        self.stepsFelt = stepsFelt; self.stepsHeard = stepsHeard; self.falseFelt = falseFelt; self.falseHeard = falseHeard
        self.noise = noise.isFinite ? noise : 0; self.peak = peak.isFinite ? peak : 0; self.simulated = simulated
        verdict = Self.judge(tapsAsked: tapsAsked, tapsFelt: tapsFelt, tapsHeard: tapsHeard, stepsFelt: stepsFelt, stepsHeard: stepsHeard,
                             falseFelt: falseFelt, falseHeard: falseHeard, walkSeconds: walkSeconds, stillSeconds: stillSeconds)
    }

    /// Only then may the silence of the wall sensor add up to "Sakin".
    public var isPassed: Bool { verdict == .good }

    /// Steps count by how far they exceed what the same wall produced with everybody standing still.
    /// Limits are cautious choices, not measured: 20 s of walking make about 30 steps. In simulated walks where fewer than half
    /// of them were felt, the same person next door read as "Sakin" for half of the time, so half is the least that passes.
    public static func judge(tapsAsked: Int, tapsFelt: Int, tapsHeard: Int, stepsFelt: Int, stepsHeard: Int,
                             falseFelt: Int, falseHeard: Int, walkSeconds: Double = 20, stillSeconds: Double = 20) -> Verdict {
        let scale = stillSeconds > 0 ? max(walkSeconds, 0) / stillSeconds : 1
        /// 2 = clearly more than standing still, 1 = somewhat, 0 = no more than chance.
        func level(_ steps: Int, _ stray: Int) -> Int {
            let expected = Double(max(stray, 0)) * scale, extra = Double(steps) - expected
            if extra >= 0.8 * max(walkSeconds, 10), Double(steps) >= 3 * expected { return 2 }
            return extra >= 4 && Double(steps) >= 2 * expected ? 1 : 0
        }
        let felt = level(stepsFelt, falseFelt), heard = level(stepsHeard, falseHeard)
        // Knocks are stronger than steps. Felt steps with knocks that were not felt came from somewhere else.
        let knocks = tapsAsked <= 0 || 3 * tapsFelt >= 2 * tapsAsked
        if felt == 2, knocks { return .good }
        if felt > 0 { return .weak }
        if heard > 0 { return .soundOnly }
        if tapsAsked > 0, knocks { return .weak }
        return tapsAsked > 0 && 3 * tapsHeard >= 2 * tapsAsked ? .soundOnly : .deaf
    }
}

/// The last wall checks on disk, newest first.
@MainActor public final class WallCheckStore: ObservableObject {
    @Published public private(set) var checks: [WallCheck] = []
    @Published public private(set) var problem: Phrase?
    public var canDismissProblem: Bool { store.canDismissProblem }
    public let cap: Int
    private let store: RowStore<WallCheck>

    public init(url: URL?, cap: Int = 50) {
        self.cap = max(cap, 1)
        store = RowStore(url: url, name: Phrase("Duvar testleri", "The wall checks"))
        checks = Array(store.load().prefix(self.cap))
        problem = store.problem
        store.changed = { [weak self] in self?.problem = $0 }
    }

    public static var defaultURL: URL { .applicationSupportDirectory.appending(path: "duvar-testleri.json") }

    public var latest: WallCheck? { checks.first }
    /// The newest check at a spot, however the user wrote its name this time.
    public func forPlace(_ place: String) -> WallCheck? {
        let wanted = Self.key(place)
        return checks.first { Self.key($0.place) == wanted }
    }
    /// Names used so far, most recent first, each once.
    public var places: [String] {
        var seen: Set<String> = []
        return checks.map(\.place).filter { !$0.isEmpty && seen.insert(Self.key($0)).inserted }
    }

    /// Adds or replaces by id. A check made with demo data is not kept.
    public func add(_ check: WallCheck) {
        guard !check.simulated else { return }
        // Not sorted by date: after the clock was set back, an old pass would stay the latest word about the wall.
        checks = Array(([check] + checks.filter { $0.id != check.id }).prefix(cap))
        store.put(checks); store.flush()
    }
    public func delete(_ id: UUID) {
        guard checks.contains(where: { $0.id == id }) else { return }
        checks.removeAll { $0.id == id }
        store.put(checks); store.flush()
    }
    public func deleteAll() { checks = []; store.deleteAll() }
    public func dismissReadProblem() { store.dismissReadProblem() }

    /// "Yatak odası" and "yatak odasi " are the same spot.
    private static func key(_ place: String) -> String {
        place.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "ı", with: "i").replacingOccurrences(of: "I", with: "i")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
