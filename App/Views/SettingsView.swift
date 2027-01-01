import SwiftUI
import RadarKit

struct SettingsView: View {
    @EnvironmentObject private var app: AppModel

    var body: some View {
        Page(Route.settings.title) {
            LanguageRows()
            PermissionRows()
            TestDataPanel(trials: app.trials)
            Rows {
                NavigationLink(value: Route.about) { ToolRow(route: .about) }.buttonStyle(Pressable())
            }
            Text(L("Ses ve görüntü kaydedilmez. Hesap ve sunucu yok. Her şey bu telefonda kalır.",
                   "No sound or picture is recorded. No account, no server. Everything stays on this phone."))
                .font(.footnote).foregroundStyle(Theme.dim)
            if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                Text("Duvar \(v)").font(.footnote).foregroundStyle(Theme.dim)
            }
        }
    }
}

/// Works at once, everywhere.
struct LanguageRows: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var language: LanguageStore
    var body: some View {
        Rows(title: "Dil / Language") {
            ForEach(AppLanguage.allCases) { l in
                let on = l == language.current
                Button { app.setLanguage(l) } label: {
                    HStack {
                        Text(l.title).font(.body.weight(on ? .semibold : .regular))
                        Spacer(minLength: 8)
                        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.calm).opacity(on ? 1 : 0).accessibilityHidden(true)
                    }
                    .padding(.horizontal, Theme.gutter).frame(minHeight: 52)
                }
                .buttonStyle(Pressable())
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

private struct PermissionRows: View {
    @State private var states: [Permission: Permission.Status] = [:]
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Rows(title: L("İzinler", "Permissions"), note: L("iOS bunları ancak ilk kez gerektiğinde sorar.", "iOS asks for these only when they are first needed.")) {
                ForEach(Permission.allCases) { p in row(p, states[p] ?? p.status) }
            }
            SettingsButton().buttonStyle(.text)
        }
        .task(id: phase) {
            guard phase == .active else { return }
            var new = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, $0.status) })
            new[.notifications] = await Permission.notificationStatus()
            if new != states { states = new }
        }
    }
    private func row(_ p: Permission, _ status: Permission.Status) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) { Text(p.title); Spacer(minLength: 0); word(status) }
                VStack(alignment: .leading, spacing: 2) { Text(p.title); word(status) }
            }
            Text(p.use).font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.gutter).padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
    private func word(_ s: Permission.Status) -> some View {
        Text(s.title).font(.subheadline).foregroundStyle(s == .denied ? Theme.warn : s == .allowed ? Theme.calm : Theme.dim)
    }
}

/// Numbers for tuning, only when the user wants that.
private struct TestDataPanel: View {
    @ObservedObject var trials: TrialRecorder
    @State private var asksToDelete = false
    @State private var file: SharedFile?
    @State private var isPreparing = false
    private struct SharedFile: Identifiable { let id = UUID(); let url: URL }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Test verisi", "Test data")).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $trials.isOn) { Text(L("Ölçüm sayılarını sakla", "Keep measured numbers")) }.tint(Theme.calm)
                Text(L("Günlükte bir kayda cevap verince ya da duvarı test edince o anın sayıları saklanır: titreşim, ses düzeyi, sinyal. Ses, görüntü, oda ve cihaz adı saklanmaz.",
                       "When you answer an entry in the log or test a wall, the numbers of that moment are kept: vibration, loudness, signal. No sound, picture, room or device name."))
                    .font(.footnote).foregroundStyle(Theme.dim)
                if let p = trials.problem { Text(p.text).font(.subheadline).foregroundStyle(Theme.warn) }
                Divider().overlay(Theme.line)
                Text(trials.count == 0 ? L("Kayıt yok", "No records")
                    : L("\(trials.count) kayıt", Words.count(trials.count, "record")) + " · " + size)
                    .font(.subheadline)
                HStack(spacing: 24) {
                    Button(isPreparing ? L("Hazırlanıyor", "Preparing") : L("Paylaş", "Share")) { share() }.buttonStyle(.text)
                    Button(L("Sil", "Delete")) { asksToDelete = true }.buttonStyle(.danger)
                        .alert(L("Test verisi silinsin mi?", "Delete the test data?"), isPresented: $asksToDelete) {
                            Button(L("Sil", "Delete"), role: .destructive) { trials.deleteAll() }
                            Button(L("Vazgeç", "Cancel"), role: .cancel) {}
                        } message: { Text(L("Günlük kalır. Geri alınamaz.", "The log stays. This cannot be undone.")) }
                }
                .disabled(trials.count == 0 || isPreparing).opacity(trials.count == 0 ? 0.4 : 1)
            }.panel()
        }
        .sheet(item: $file) { ShareSheet(url: $0.url).presentationDetents([.medium, .large]) }
    }
    private var size: String { Int64(trials.size).formatted(.byteCount(style: .file).locale(AppLanguage.current.locale)) }
    private func share() {
        isPreparing = true
        Task {
            if let url = await trials.export() { file = SharedFile(url: url) }
            isPreparing = false
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}

/// What the phone can and cannot do, and what the four answers mean.
struct AboutView: View {
    var body: some View {
        Page(Route.about.title) {
            Text(L("Telefon duvarın arkasını göremez. Oradan gelen işaretleri ölçer.", "A phone cannot see behind a wall. It measures signs that come from there."))
                .font(.title2.weight(.semibold))
            list(L("Yapabildiği", "What it can do"), "checkmark", Theme.calm, [
                L("Duvara yaslanınca adım ve darbeleri dinler.", "Listens for steps and knocks when it leans on the wall."),
                L("Miyavlama ve havlamayı sesinden tanır.", "Recognises meows and barks."),
                L("Evdeki Bluetooth sinyalindeki oynamayı ölçer.", "Measures how Bluetooth signals at home waver."),
                L("Önceden taradığın odayı duvarın üstüne çizer.", "Draws a room you scanned earlier over the wall."),
                L("Odadaki ikinci telefonun gördüğünü gösterir.", "Shows what a second phone in the room sees."),
            ])
            list(L("Yapamadığı", "What it cannot do"), "xmark", Theme.warn, [
                L("Kıpırdamadan duran birini fark etmez.", "It does not notice somebody who keeps still."),
                L("Evin boş olduğunu söyleyemez.", "It cannot say that the home is empty."),
                L("Kamera olmadan insan mı hayvan mı, ayırt edemez.", "Without a camera it cannot tell a person from a pet."),
                L("Her duvardan duymaz. Önce duvarı test et.", "It does not hear through every wall. Test the wall first."),
            ])
            Meanings()
        }
    }
    private func list(_ head: String, _ icon: String, _ colour: Color, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(head).font(.headline).foregroundStyle(colour).accessibilityAddTraits(.isHeader)
            ForEach(lines, id: \.self) { l in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: icon).font(.footnote.weight(.bold)).foregroundStyle(colour).accessibilityHidden(true)
                    Text(l).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.panel()
    }
}
