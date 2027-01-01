import SwiftUI
import RadarKit
import ContactUI
import LinkUI
import RadioUI
import SonarUI
import XrayUI

struct RootView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var language: LanguageStore
    @EnvironmentObject private var guardian: GuardController

    var body: some View {
        VStack(spacing: 0) {
            if app.isDemo { DemoBanner() }
            if guardian.isOn { GuardRunningView() } else { tabs }
        }
        .environment(\.demoIsAnnounced, app.isDemo)
        .background(Theme.ink.ignoresSafeArea())
        .fullScreenCover(item: $app.cover) { cover in
            Group {
                switch cover {
                case .firstLaunch(let page): FirstLaunchView(page: page)
                case .wallCheck: WallCheckCover()
                }
            }
            .environmentObject(app).environmentObject(language).environmentObject(guardian)
            .environment(\.locale, language.current.locale)
        }
        .onAppear { DispatchQueue.main.async { app.makeRest() } }
    }

    private var tabs: some View {
        TabView(selection: $app.tab) {
            Tab(AppTab.live.title, systemImage: AppTab.live.icon, value: .live) {
                NavigationStack(path: $app.livePath) { HomeView().navigationDestination(for: Route.self) { RouteView(route: $0) } }
            }
            Tab(AppTab.diary.title, systemImage: AppTab.diary.icon, value: .diary) {
                // The demo has a diary of its own.
                NavigationStack { DiaryView(log: app.log, pets: app.pets).id(app.isDemo) }
            }
            Tab(AppTab.tools.title, systemImage: AppTab.tools.icon, value: .tools) {
                NavigationStack(path: $app.toolsPath) { ToolsView().navigationDestination(for: Route.self) { RouteView(route: $0) } }
            }
        }
        .tint(Theme.calm)
    }
}

/// Always visible in demo mode, above every screen including guard mode.
struct DemoBanner: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var language: LanguageStore
    var body: some View {
        HStack(spacing: 12) {
            Text(L("DEMO: gerçek ölçüm değil", "DEMO: not a real measurement")).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(L("Kapat", "Close")) { app.stopDemo() }.buttonStyle(TextButton(colour: Theme.ink)).font(.subheadline)
                .accessibilityLabel(L("Demoyu kapat", "Stop the demo"))
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .padding(.horizontal, Theme.gutter)
        .foregroundStyle(Theme.ink).background(Theme.text, ignoresSafeAreaEdges: .horizontal)
        .accessibilityElement(children: .contain)
    }
}

/// The wall check lies over everything, because its steps lead from one to the next.
private struct WallCheckCover: View {
    @EnvironmentObject private var app: AppModel
    var body: some View {
        VStack(spacing: 0) {
            if app.isDemo { DemoBanner() }
            WallCheckView(engine: app.sensors.contact, store: app.checks, onDone: { app.wallCheckClosed() })
        }
        .background(Theme.ink.ignoresSafeArea())
        .environment(\.demoIsAnnounced, app.isDemo)
        // One turn later: which of the two views hears of it first is not promised.
        .onDisappear { DispatchQueue.main.async { app.wallCheckGone() } }
    }
}

struct RouteView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var language: LanguageStore
    let route: Route

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.ink.ignoresSafeArea())
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var content: some View {
        switch route {
        case .settings: SettingsView()
        case .about: AboutView()
        case .checks: ChecksView(checks: app.checks)
        case .guardMode: GuardSetupView()
        // The screens of the modules are made anew in another language. They hold nothing that is not in their engine.
        case .contact, .radio, .xray, .link, .sonar: sensor.id(language.current)
        }
    }

    @ViewBuilder private var sensor: some View {
        if app.isDemo, route == .sonar {
            SonarScreen(engine: app.sensors.demoSonar)
        } else if app.isDemo, route == .xray, app.sensors.xray.phase == .scanPaused || app.sensors.xray.phase == .saving {
            // A real scan that is not finished stays as it is; it must not appear as part of the demo.
            Text(L("Yarım kalmış bir tarama var. Demoyu kapat, taramayı bitir ya da bırak.", "There is an unfinished scan. Close the demo, then finish or discard the scan."))
                .foregroundStyle(Theme.dim).padding(Theme.gutter).frame(maxHeight: .infinity, alignment: .top)
        } else if app.isDemo, let kind = route.kind, app.sensors.all[kind]?.setDemo == nil {
            DemoSensorView(kind: kind, route: route, live: app.live)
        } else {
            switch route {
            case .contact: ContactScreen(engine: app.sensors.contact) { app.openWallCheck() }
            case .radio: RadioScreen(engine: app.sensors.radio)
            case .xray: XrayScreen(engine: app.sensors.xray)
            case .link: LinkScreen(engine: app.sensors.link)
            case .sonar: SonarScreen(engine: app.sensors.sonar)
            default: EmptyView()
            }
        }
    }
}

/// What a sensor screen shows in demo mode when its engine has no demo of its own.
struct DemoSensorView: View {
    let kind: SensorKind
    let route: Route
    @ObservedObject var live: LiveReading

    var body: some View {
        Page(route.title) {
            VStack(alignment: .leading, spacing: 8) {
                let sensor = live.picture.reading.sensors.first { $0.kind == kind }
                Text(sensor?.shortWord ?? L("Demoda yok", "Not in the demo")).font(Theme.reading(36)).minimumScaleFactor(0.6)
                    .foregroundStyle(sensor?.colour ?? Theme.dim)
                if let sensor, sensor.word.lowercased() != sensor.shortWord.lowercased() { Text(sensor.word).foregroundStyle(Theme.dim) }
            }.panel().accessibilityElement(children: .combine)
            Text(route.when).foregroundStyle(Theme.dim)
            Text(L("Gerçek ölçüm için demoyu kapat.", "Close the demo for a real measurement.")).foregroundStyle(Theme.dim)
        }
    }
}
