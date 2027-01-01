import SwiftUI
import RadarKit

@main struct WallRadarApp: App {
    @StateObject private var app = AppModel(options: LaunchOptions())
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Root(app: app, language: app.language)
        }
        .onChange(of: phase) { _, new in
            switch new {
            case .background: app.enterBackground()
            case .active: app.enterForeground()
            default: break
            }
        }
    }
}

private struct Root: View {
    let app: AppModel
    @ObservedObject var language: LanguageStore
    var body: some View {
        RootView()
            .environmentObject(app)
            .environmentObject(language)
            .environmentObject(app.guardian)
            .preferredColorScheme(.dark)
            .tint(Theme.calm)
            // Dates and numbers follow the language of the app, whatever the phone's is.
            .environment(\.locale, language.current.locale)
    }
}
