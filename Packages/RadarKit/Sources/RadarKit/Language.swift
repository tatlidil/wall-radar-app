import Foundation
import Combine
import os

/// The language of everything the app says. Chosen inside the app, independent of the phone's language.
public enum AppLanguage: String, Codable, Sendable, CaseIterable, Identifiable {
    case turkish = "tr", english = "en"
    public var id: String { rawValue }
    /// Its own name, never translated.
    public var title: String { self == .turkish ? "Türkçe" : "English" }
    public var locale: Locale { Locale(identifier: self == .turkish ? "tr_TR" : "en_US") }

    private static let stored = OSAllocatedUnfairLock(initialState: AppLanguage.turkish)
    @TaskLocal private static var override: AppLanguage?
    /// Safe on any thread. Turkish until `LanguageStore` has been created, so tests do not depend on the machine.
    public static var current: AppLanguage { override ?? stored.withLock { $0 } }
    static func store(_ l: AppLanguage) { stored.withLock { $0 = l } }
    /// Everything `body` says is in this language, whatever is chosen in the app.
    public static func using<T>(_ l: AppLanguage, _ body: () throws -> T) rethrows -> T { try $override.withValue(l, operation: body) }

    /// The first language the phone asks for: Turkish if that is Turkish, English for everybody else.
    public static func ofPhone(_ preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        preferred.first?.lowercased().hasPrefix("tr") == true ? .turkish : .english
    }
}

/// Both languages side by side; the compiler does not accept a text without its translation.
/// Use it for words that are put on screen right away. Whatever is stored or published needs a `Phrase`.
public func L(_ turkish: @autoclosure () -> String, _ english: @autoclosure () -> String) -> String {
    AppLanguage.current == .turkish ? turkish() : english()
}

/// A sentence that outlives a change of language: sensor states, details, problems.
public struct Phrase: Codable, Sendable, Hashable {
    public var turkish: String
    public var english: String
    public init(_ turkish: String, _ english: String) { self.turkish = turkish; self.english = english }
    /// Says the same thing once in each language: `Phrase { ContactWording.detail(s) }`.
    public init(_ say: () -> String) {
        turkish = AppLanguage.using(.turkish, say); english = AppLanguage.using(.english, say)
    }
    public static let empty = Phrase("", "")
    public var isEmpty: Bool { turkish.isEmpty && english.isEmpty }
    public var text: String { L(turkish, english) }
}

/// What the user chose. One instance for the whole app; its change redraws the screens, never the engines.
@MainActor public final class LanguageStore: ObservableObject {
    private static let key = "language"
    private let defaults: UserDefaults
    @Published public var current: AppLanguage {
        didSet {
            guard current != oldValue else { return }
            AppLanguage.store(current)
            defaults.set(current.rawValue, forKey: Self.key)
        }
    }
    public init(defaults: UserDefaults = .standard, force: AppLanguage? = nil) {
        self.defaults = defaults
        current = force ?? defaults.string(forKey: Self.key).flatMap(AppLanguage.init) ?? .ofPhone()
        AppLanguage.store(current)
    }
}

/// Lists, times and numbers in the chosen language.
public enum Words {
    /// "Duvar", "Duvar ve Radyo", "Duvar, Radyo ve Kamera" · "Wall, Radio and Camera"
    public static func list(_ items: [String]) -> String {
        guard let last = items.last else { return "" }
        return items.count == 1 ? last : items.dropLast().joined(separator: ", ") + L(" ve ", " and ") + last
    }
    /// "şimdi", "12 sn önce", "4 gün önce" · "now", "12 s ago", "4 days ago"
    public static func ago(_ seconds: TimeInterval) -> String {
        switch seconds {
        case ..<2: return L("şimdi", "now")
        case ..<60: let n = Int(seconds); return L("\(n) sn önce", "\(n) s ago")
        case ..<3600: let n = Int(seconds / 60); return L("\(n) dk önce", "\(n) min ago")
        case ..<86400: let n = Int(seconds / 3600); return L("\(n) sa önce", "\(n) h ago")
        default: let n = Int(seconds / 86400); return L("\(n) gün önce", count(n, "day") + " ago")
        }
    }
    /// "8 sn", "3 dk", "1 sa 5 dk" · "8 s", "3 min", "1 h 5 min"
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = max(Int(seconds.rounded()), 1), sec = L("sn", "s"), min = L("dk", "min"), h = L("sa", "h")
        if s < 60 { return "\(s) \(sec)" }
        if s < 3600 { return s % 60 == 0 || s >= 600 ? "\(s / 60) \(min)" : "\(s / 60) \(min) \(s % 60) \(sec)" }
        return s % 3600 < 60 ? "\(s / 3600) \(h)" : "\(s / 3600) \(h) \(s % 3600 / 60) \(min)"
    }
    /// "2,3" · "2.3"
    public static func number(_ value: Double, digits: Int = 1) -> String {
        value.formatted(.number.precision(.fractionLength(digits)).locale(AppLanguage.current.locale))
    }
    /// "%42" · "42%"
    public static func percent(_ share: Double) -> String {
        let n = Int((share * 100).rounded(.down)); return L("%\(n)", "\(n)%")
    }
    /// English only, Turkish has no plural after a number: "1 step", "3 steps".
    public static func count(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n) " + (n == 1 ? one : many ?? one + "s") }
}
