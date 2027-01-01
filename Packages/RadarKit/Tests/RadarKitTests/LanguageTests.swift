import Testing
import Foundation
@testable import RadarKit

/// Tests may write a detail in one language only. The app cannot.
extension Phrase: ExpressibleByStringLiteral { public init(stringLiteral s: String) { self.init(s, s) } }

/// Settings in memory only, so that tests leave no files in the Preferences folder. Reading it twice stands for a relaunch.
final class TestDefaults: UserDefaults, @unchecked Sendable {
    private var kept: [String: Any] = [:]
    init() { super.init(suiteName: nil)! }
    override func object(forKey key: String) -> Any? { kept[key] }
    override func data(forKey key: String) -> Data? { kept[key] as? Data }
    override func bool(forKey key: String) -> Bool { kept[key] as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { kept[key] = value }
    override func set(_ value: Bool, forKey key: String) { kept[key] = value }
    override func removeObject(forKey key: String) { kept[key] = nil }
}

@Suite struct LanguageTests {
    @Test func aPhraseFollowsTheLanguage() {
        let p = Phrase { L("3 adım", Words.count(3, "step")) + " " + Words.number(1.9) }
        #expect(p.turkish == "3 adım 1,9" && p.english == "3 steps 1.9")
        #expect(p.text == p.turkish)
        AppLanguage.using(.english) { #expect(p.text == p.english) }
    }
    @Test func wordsInEnglish() {
        AppLanguage.using(.english) {
            #expect(Words.list(["A", "B", "C"]) == "A, B and C" && Words.ago(1) == "now" && Words.ago(90_000) == "1 day ago")
            #expect(Words.duration(3900) == "1 h 5 min" && Words.percent(0.42) == "42%" && Words.count(1, "beat") == "1 beat")
            #expect(HomeStatus.motion.title == "Movement" && SensorKind.contact.title == "Wall" && DemoScript.salon.name == "Living room")
        }
    }
    @Test func phoneLanguageDecidesOnlyTheFirstTime() {
        #expect(AppLanguage.ofPhone(["tr-US", "en"]) == .turkish && AppLanguage.ofPhone(["en-US", "tr"]) == .english && AppLanguage.ofPhone([]) == .english)
    }
    @Test func explanationsHaveBothLanguages() {
        var f = FusionEngine()
        f.setState(.contact, .paused(Phrase("Telefon hareket ediyor.", "The phone is moving.")))
        #expect(f.evaluate(at: 1).explanation == "Telefon hareket ediyor.")
        #expect(AppLanguage.using(.english) { f.evaluate(at: 1.5).explanation } == "The phone is moving.")
    }
}
