import SwiftUI
import RadarKit

/// The main action of a screen, or with `filled: false` its quieter opposite.
struct Wide: ButtonStyle {
    var filled = true
    var colour = Theme.calm
    var label = Theme.ink
    var outline = Theme.line
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.vertical, 13).padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(filled ? label : colour)
            .background { if filled { shape.fill(colour) } else { shape.stroke(outline, lineWidth: 1) } }
            .contentShape(shape)
            .opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
    }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }
}

/// Text that can be tapped. It sets its colour itself, because the colour of the surrounding text would hide a tint.
struct TextButton: ButtonStyle {
    var colour = Theme.calm
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fontWeight(.semibold).foregroundStyle(colour)
            .frame(minHeight: 44).contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
extension ButtonStyle where Self == TextButton {
    static var text: TextButton { TextButton() }
    static var danger: TextButton { TextButton(colour: Theme.warn) }
}

extension View {
    /// Always takes the room of `count` full lines, also when the text is shorter, empty or drawn smaller to fit.
    /// The font has to be set outside.
    func keepingLines(_ count: Int, smallest: CGFloat = 0.7) -> some View {
        Text(verbatim: "A").lineLimit(count, reservesSpace: true).hidden().accessibilityHidden(true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topLeading) { lineLimit(count).minimumScaleFactor(smallest) }
    }
}

/// A row or card that is a button as a whole.
struct Pressable: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle()).opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// A scrolling screen. When the language changes its content is made anew, and the place in it stays.
struct Page<Content: View>: View {
    @EnvironmentObject private var language: LanguageStore
    private let title: () -> String
    private let content: () -> Content
    init(_ title: @autoclosure @escaping () -> String, @ViewBuilder content: @escaping () -> Content) { self.title = title; self.content = content }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.gutter)
                .id(language.current)
        }
        .background(Theme.ink.ignoresSafeArea())
        .foregroundStyle(Theme.text)
        .navigationTitle(title())
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A titled group of rows on one panel, with a line between them.
struct Rows<Content: View>: View {
    var title: String?
    var note: String?
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).font(.headline).accessibilityAddTraits(.isHeader) }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row
                        if row.id != rows.last?.id { Divider().overlay(Theme.line).padding(.leading, Theme.gutter) }
                    }
                }
            }
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            if let note { Text(note).font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// A problem or a piece of news that needs a look, with what can be done about it.
struct Notice<Actions: View>: View {
    let text: String
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            actions
        }
        .font(.subheadline).panel()
    }
}

struct SettingsButton: View {
    @Environment(\.openURL) private var open
    var body: some View {
        Button(L("Ayarlar’ı aç", "Open Settings")) { if let url = URL(string: UIApplication.openSettingsURLString) { open(url) } }
    }
}

// MARK: Words and colours

extension HomeStatus {
    var colour: Color {
        switch self { case .calm: Theme.calm; case .motion: Theme.motion; case .unsure: Theme.text; case .noReading: Theme.dim }
    }
}

extension SensorReading {
    var word: String {
        switch verdict {
        case .motion: detail.flatMap { $0.isEmpty ? nil : $0.text } ?? L("hareket", "movement")
        case .quiet: L("sakin", "quiet")
        case .unclear: L("belirsiz", "unclear")
        case .unmeasured(let why), .blind(let why): why.text
        case .stale: age.map { L("veri kesildi, \(Words.ago($0))", "data stopped \(Words.ago($0))") } ?? L("veri kesildi", "data stopped")
        case .calibrating(let p): L("sessizliği öğreniyor, \(Words.percent(p))", "learning the quiet, \(Words.percent(p))")
        case .waiting: L("ilk veri bekleniyor", "waiting for data")
        }
    }
    var shortWord: String {
        switch verdict {
        case .motion: L("Hareket", "Movement")
        case .quiet: L("Sakin", "Quiet")
        case .unclear, .unmeasured: L("Belirsiz", "Unclear")
        case .stale, .blind, .waiting: L("Ölçüm yok", "No reading")
        case .calibrating(let p): Words.percent(p)
        }
    }
    var colour: Color {
        switch verdict {
        case .motion: Theme.motion
        case .quiet: Theme.calm
        case .blind, .stale: Theme.warn
        case .unclear, .unmeasured, .calibrating, .waiting: Theme.dim
        }
    }
}

extension SensorState {
    /// nil while switched off.
    var word: String? {
        switch self {
        case .idle: nil
        case .calibrating(let p): L("Sessizliği öğreniyor, \(Words.percent(p))", "Learning the quiet, \(Words.percent(p))")
        case .running: L("Çalışıyor", "Working")
        case .paused(let why), .unavailable(let why): why.text
        }
    }
    var colour: Color {
        switch self { case .running: Theme.calm; case .paused, .unavailable: Theme.warn; default: Theme.dim }
    }
}

extension WallCheck.Verdict {
    var colour: Color { switch self { case .good: Theme.calm; case .weak, .soundOnly: Theme.text; case .deaf: Theme.warn } }
    var icon: String {
        switch self { case .good: "checkmark.circle"; case .weak: "circle.bottomhalf.filled"; case .soundOnly: "waveform"; case .deaf: "xmark.circle" }
    }
}

extension HomeEvent {
    var title: String {
        switch note {
        case .phoneMoved: return L("Telefon yerinden oynadı", "The phone was moved")
        case .guardRun: return L("Evi dinleme", "Guarding")
        case .gap: return L("Dinleme boşluğu", "Gap in guarding")
        case nil: break
        }
        if sensors.isEmpty, label == .missed { return L("Uygulama kaçırdı", "Missed by the app") }
        return certain ? L("Hareket", "Movement") : L("Belki hareket", "Maybe movement")
    }
    /// A stretch of guard mode, not something that happened at home.
    var isRun: Bool { switch note { case .guardRun, .gap: true; default: false } }
}

extension TimeInterval {
    /// Seconds since the reference date, as this app stores every moment.
    var date: Date { Date(timeIntervalSinceReferenceDate: self) }
}

extension Date {
    /// "18:05" · "6:05 PM"
    var clock: String { formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: AppLanguage.current.locale)) }
    /// "bugün", "dün", "3 Ara"
    var day: String {
        let cal = Calendar.current
        if cal.isDateInToday(self) { return L("bugün", "today") }
        if cal.isDateInYesterday(self) { return L("dün", "yesterday") }
        return formatted(Date.FormatStyle(locale: AppLanguage.current.locale).day().month(.abbreviated))
    }
    /// "bugün 18:05"
    var when: String { "\(day) \(clock)" }
    /// "28 Aralık Pazartesi" · "Monday, December 28"
    var longDay: String { formatted(Date.FormatStyle(locale: AppLanguage.current.locale).day().month(.wide).weekday(.wide)) }
}
