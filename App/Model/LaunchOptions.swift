import Foundation
import RadarKit

/// Launch arguments, used for screenshots:
/// `-demo` starts demo mode, `-demoTime 35` starts its story at that second, `-language en|tr` for this launch only,
/// `-screen <name>` opens a screen.
///
/// Names: home, why (sheet with the sources of the reading), wallcheck, diary, diary-pets, diary-movement, diary-guard, event (newest row
/// opened), missed, tools, contact, radio, xray, link, sonar, checks, guard, settings, about, language (first launch), choices (its
/// second page). With `-demo` also guard-running and guard-alarm (still pictures) and guard-start (runs).
struct LaunchOptions {
    var demo = false
    var demoTime: TimeInterval = 0
    var screen: String?
    var language: AppLanguage?

    init(_ args: [String] = ProcessInfo.processInfo.arguments) {
        func value(_ name: String) -> String? {
            args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        demo = args.contains("-demo")
        demoTime = value("-demoTime").flatMap(TimeInterval.init) ?? 0
        screen = value("-screen")
        language = value("-language").flatMap(AppLanguage.init)
    }
}
