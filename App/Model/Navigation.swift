import Foundation
import RadarKit

enum AppTab: String, Hashable, CaseIterable {
    case live, diary, tools
    var title: String {
        switch self { case .live: L("Canlı", "Live"); case .diary: L("Günlük", "Log"); case .tools: L("Araçlar", "Tools") }
    }
    var icon: String {
        switch self { case .live: "waveform.path"; case .diary: "list.bullet"; case .tools: "square.grid.2x2" }
    }
}

/// A screen that is pushed inside a tab.
enum Route: String, Hashable, CaseIterable {
    case contact, radio, xray, link, sonar
    case guardMode = "guard"
    case checks, settings, about

    /// The five ways of looking.
    static let ways: [Route] = [.contact, .radio, .xray, .link, .sonar]

    var kind: SensorKind? {
        switch self {
        case .contact: .contact; case .radio: .radio; case .xray: .xray; case .link: .camera; case .sonar: .sonar
        default: nil
        }
    }
    init(_ kind: SensorKind) {
        self = switch kind { case .contact: .contact; case .radio: .radio; case .xray: .xray; case .camera: .link; case .sonar: .sonar }
    }

    var title: String {
        switch self {
        case .contact: L("Duvara daya", "Lean on wall")
        case .radio: L("Radyo", "Radio")
        case .xray: L("Röntgen", "X-ray")
        case .link: L("İkinci telefon", "Second phone")
        case .sonar: "Sonar"
        case .guardMode: L("Evi dinlesin", "Guard the home")
        case .checks: L("Duvar testleri", "Wall checks")
        case .settings: L("Ayarlar", "Settings")
        case .about: L("Telefon ne yapabilir?", "What can the phone do?")
        }
    }
    /// One line: when does this way work.
    var when: String {
        switch self {
        case .contact: L("Duvardan gelen adım ve darbeleri dinler.", "Listens for steps and knocks in the wall.")
        case .radio: L("Bluetooth sinyali oynarsa sezer. Dolaylı ve yavaş.", "Notices when Bluetooth signals waver. Indirect and slow.")
        case .xray: L("Taradığın odayı duvarın üstüne çizer. Canlı değildir.", "Draws a scanned room over the wall. Not live.")
        case .link: L("Odadaki ikinci telefon görür. En kesin yol.", "A phone in the room sees. The surest way.")
        case .sonar: L("Aynı odada ya da açık kapıda. Ses duvarı geçmez.", "Same room or an open door. Sound stops at walls.")
        case .guardMode: L("Evden çıkarken. Hareket olursa bu telefon uyarır.", "For when you leave. This phone alerts on movement.")
        case .checks: L("Hangi duvardan ne duyulduğu.", "What came through which wall.")
        case .settings: L("Dil, izinler, test verisi.", "Language, permissions, test data.")
        case .about: L("Yapabildikleri ve yapamadıkları.", "What it can and cannot do.")
        }
    }
    var icon: String {
        switch self {
        case .contact: "iphone.gen3.radiowaves.left.and.right"
        case .radio: "antenna.radiowaves.left.and.right"
        case .xray: "cube.transparent"
        case .link: "iphone.gen3.badge.play"
        case .sonar: "dot.radiowaves.right"
        case .guardMode: "ear"
        case .checks: "checklist"
        case .settings: "gearshape"
        case .about: "questionmark.circle"
        }
    }
}

/// What lies above all tabs.
enum Cover: Identifiable, Equatable {
    case firstLaunch(FirstLaunchPage), wallCheck
    var id: String { switch self { case .firstLaunch: "first"; case .wallCheck: "check" } }
}
enum FirstLaunchPage: Equatable { case language, choices }
