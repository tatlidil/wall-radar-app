import SwiftUI
import RadarKit

/// Araçlar: everything that is not looked at every day.
struct ToolsView: View {
    @EnvironmentObject private var app: AppModel

    var body: some View {
        Page(AppTab.tools.title) {
            Rows(title: L("Yöntemler", "Ways to measure")) {
                ForEach(Route.ways, id: \.self) { route in link(route) { WayRow(route: route, states: app.states, isDemo: app.isDemo) } }
            }
            CheckRows(checks: app.checks)
            Rows(title: L("Evden çıkarken", "When you leave")) { link(.guardMode) { ToolRow(route: .guardMode) } }
            Rows(title: L("Uygulama", "App")) {
                Button { if app.isDemo { app.stopDemo() } else { app.startDemo(); app.tab = .live } } label: {
                    ToolRow(icon: app.isDemo ? "stop.circle" : "play.circle", title: app.isDemo ? L("Demoyu kapat", "Stop the demo") : L("Demoyu izle", "Watch the demo"),
                            line: L("Uydurma verilerle nasıl göründüğü.", "What it looks like, with made-up data."), leads: false)
                }.buttonStyle(Pressable())
                link(.about) { ToolRow(route: .about) }
                link(.settings) { ToolRow(route: .settings) }
            }
        }
    }
    private func link(_ route: Route, @ViewBuilder label: () -> some View) -> some View {
        NavigationLink(value: route, label: label).buttonStyle(Pressable())
    }
}

/// The last wall check and a way to make another.
private struct CheckRows: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var checks: WallCheckStore
    var body: some View {
        Rows(title: L("Duvar testi", "Wall check")) {
            Button { app.openWallCheck() } label: {
                ToolRow(icon: "hand.tap", title: checks.latest == nil ? L("Duvarı test et", "Test the wall") : L("Yeni test", "New check"),
                        line: L("Bu duvardan adım duyuluyor mu, öğren.", "Find out whether steps come through this wall."), leads: false)
            }.buttonStyle(Pressable())
            if let c = checks.latest {
                NavigationLink(value: Route.checks) {
                    ToolRow(icon: c.verdict.icon, title: L("Bugüne kadarki testler", "Checks so far"),
                            line: [c.place, c.verdict.title, c.date.day].filter { !$0.isEmpty }.joined(separator: " · "))
                }.buttonStyle(Pressable())
            }
        }
    }
}

struct ToolRow: View {
    let icon: String, title: String, line: String
    var colour = Theme.dim
    /// Opens another screen.
    var leads = true
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        HStack(spacing: 12) {
            if !type.isAccessibilitySize {
                Image(systemName: icon).font(.title3).foregroundStyle(Theme.dim).frame(width: 30).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                // Two lines are always kept, so a sensor that has more to say moves nothing below it.
                Text(line).font(.subheadline).foregroundStyle(colour)
                    .lineLimit(type.isAccessibilitySize ? 12 : 2, reservesSpace: !type.isAccessibilitySize)
            }
            Spacer(minLength: 0)
            if leads { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.dim).accessibilityHidden(true) }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}
extension ToolRow {
    init(route: Route) { self.init(icon: route.icon, title: route.title, line: route.when) }
}

/// One way of looking: what it is for, or what its sensor says while it is switched on.
private struct WayRow: View {
    let route: Route
    @ObservedObject var states: EngineStates
    let isDemo: Bool
    var body: some View {
        let state = isDemo ? nil : route.kind.flatMap { states.all[$0] }
        ToolRow(icon: route.icon, title: route.title, line: state?.word ?? route.when, colour: state?.word == nil ? Theme.dim : state?.colour ?? Theme.dim)
    }
}

// MARK: Wall checks

struct ChecksView: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var language: LanguageStore
    @ObservedObject var checks: WallCheckStore
    @State private var asked: WallCheck?

    var body: some View {
        List {
            if let p = checks.problem {
                Notice(text: p.text) { if checks.canDismissProblem { Button(L("Gördüm", "Got it")) { checks.dismissReadProblem() }.buttonStyle(.text) } }
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            Section {
                ForEach(checks.checks) { c in
                    CheckRow(check: c, language: language.current).listRowBackground(Theme.panel).listRowSeparatorTint(Theme.line)
                        .swipeActions { Button(L("Sil", "Delete"), role: .destructive) { checks.delete(c.id) }.tint(Theme.warn) }
                }
            } footer: {
                Text(checks.checks.isEmpty ? L("Henüz test yok.", "No checks yet.")
                    : L("Bir sonuç yalnız o nokta için geçerlidir. Telefonu başka yere koyarsan yeniden test et.",
                        "A result holds for that spot only. Test again when you put the phone somewhere else."))
                    .foregroundStyle(Theme.dim)
            }
            Section { Button(L("Yeni test", "New check")) { app.openWallCheck() }.buttonStyle(Wide()).listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
        }
        .listStyle(.insetGrouped).scrollContentBackground(.hidden)
    }
}

private struct CheckRow: View {
    let check: WallCheck
    let language: AppLanguage
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if !type.isAccessibilitySize { Image(systemName: check.verdict.icon).accessibilityHidden(true) }
                Text(check.verdict.title)
            }
                .font(.body.weight(.medium)).foregroundStyle(check.verdict.colour)
            Text([check.place, check.date.when].filter { !$0.isEmpty }.joined(separator: " · ")).font(.subheadline)
            Text(check.verdict.meaning).font(.subheadline).foregroundStyle(Theme.dim)
            Text(L("Vuruş: \(check.tapsFelt)/\(check.tapsAsked) hissedildi, \(check.tapsHeard)/\(check.tapsAsked) duyuldu. Yürürken: \(check.stepsFelt) hissedildi, \(check.stepsHeard) duyuldu.",
                   "Knocks: \(check.tapsFelt)/\(check.tapsAsked) felt, \(check.tapsHeard)/\(check.tapsAsked) heard. Walking: \(check.stepsFelt) felt, \(check.stepsHeard) heard."))
                .font(.footnote).foregroundStyle(Theme.dim)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
