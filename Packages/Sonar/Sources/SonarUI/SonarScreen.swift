#if os(iOS)
import RadarKit
import SonarCore
import SwiftUI
import UIKit

public struct SonarScreen: View {
    @ObservedObject var engine: SonarEngine
    @Environment(\.scenePhase) private var phase
    /// Read so that a change of language redraws the texts.
    @Environment(\.locale) private var locale
    public init(engine: SonarEngine) { self.engine = engine }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if engine.isDemo { DemoNotice() }
                SonarReadout(engine: engine, live: engine.live)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Son 20 saniye, telefona uzaklık", "Last 20 seconds, distance from the phone")).font(.footnote).foregroundStyle(Theme.dim)
                    WaterfallView(live: engine.live).frame(height: 260)
                    Text(L("Turuncu: hareket eden yankı. Üstündeki daha soluk çizgiler aynı yankının duvardan sekmiş hali olabilir. Çizgili alan: ölçüm yok.",
                           "Orange: a moving echo. Fainter lines above it may be the same echo bounced off a wall. Hatched: no reading."))
                        .font(.caption).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                }
                .panel()
                if !engine.isDemo || engine.isActive { controls }
                notes
            }
            .padding(Theme.gutter)
        }
        .background(Theme.ink)
        .safeAreaInset(edge: .bottom) { startBar }
        .onAppear { engine.checkPermission() }
        .onChange(of: phase) { _, new in if new == .active { engine.checkPermission() } }
        .onDisappear { engine.fadeOut() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !engine.isDemo {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Ses gücü", "Loudness")).font(.subheadline).foregroundStyle(Theme.text)
                    Picker(L("Ses gücü", "Loudness"), selection: Binding(get: { engine.level }, set: { engine.setLevel($0) })) {
                        ForEach(SonarLevel.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(L("Orta ile başla, telefonun sesi de yarının üstünde olsun. Kısıkken yalnız yakını duyar. Hayvanların rahatsız olursa kıs ya da durdur.",
                           "Start with Medium and keep the phone’s volume above half. When it is low, it only hears what is close. If your pets are bothered, lower it or stop."))
                        .font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                }
            }
            if engine.isActive {
                if !engine.isDemo { Divider().overlay(Theme.line) }
                Button { engine.recalibrate() } label: {
                    Text(L("Sessiz odayı yeniden öğren", "Learn the quiet room again")).font(.subheadline.weight(.medium)).foregroundStyle(Theme.calm)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
            }
        }
        .panel()
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Aynı odada ya da açık kapıdan çalışır. Kapalı duvarın arkasını göremez.", "Works in the same room or through an open door. It cannot see behind a closed wall."))
            Text(L("Telefonu sabit bir yere koy, alt kenarı odaya baksın. İlk saniyelerde kimse kıpırdamasın.", "Put the phone somewhere steady with its bottom edge facing the room. Nobody should move for the first few seconds."))
            Text(L("Telefonun kendi hoparlörü zayıf: bir insanı tahminen 1–2 metreye, çok sessiz bir odada biraz daha uzağa kadar duyar. Ölçerken o anki mesafe yukarıda yazar. Grafikteki 6 metre bir söz değildir.",
                   "The phone’s own speaker is weak: it hears a person up to an estimated 1–2 metres, a little farther in a very quiet room. The current distance is shown above while it measures. The 6 metres of the graph are not a promise."))
            Text(L("Kıpırdamayan birini göstermez. İnsan mı hayvan mı, ayırt edemez.", "It does not show somebody who sits still, and it cannot tell a person from an animal."))
            if !engine.isDemo, engine.isMotionDenied {
                Text(L("Hareket izni kapalı. Telefon oynarsa bunu odadaki hareket sanabilir.", "Motion access is off. If the phone moves, it may take that for movement in the room.")).foregroundStyle(Theme.warn)
                if let url = Self.settings {
                    Link(L("Ayarlar’ı aç", "Open Settings"), destination: url).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.calm).frame(minHeight: 44)
                }
            }
        }
        .font(.subheadline).foregroundStyle(Theme.dim)
        .fixedSize(horizontal: false, vertical: true)
        .panel()
    }

    private static let settings = URL(string: UIApplication.openSettingsURLString)

    private var startBar: some View {
        VStack(spacing: 10) {
            Text(hint)
                .font(.footnote).foregroundStyle(Theme.text).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            // Without the microphone no start can work, so the way to it is the main step.
            if engine.isMicrophoneDenied, !engine.isActive, let url = Self.settings {
                Link(destination: url) { label(L("Ayarlar’ı aç", "Open Settings"), isMain: true) }
            } else {
                Button { engine.isActive ? engine.fadeOut() : engine.start() } label: {
                    label(engine.isActive ? L("Durdur", "Stop") : engine.isDemo ? L("Demoyu başlat", "Start the demo") : L("Sesi başlat", "Start the sound"), isMain: !engine.isActive)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(Theme.gutter)
        .background(Theme.ink)
    }

    private func label(_ title: String, isMain: Bool) -> some View {
        Text(title)
            .font(.headline).foregroundStyle(isMain ? Theme.ink : Theme.text)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(isMain ? Theme.calm : Theme.line, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }

    private var hint: String {
        if engine.isDemo { return L("Demoda ses çıkmaz.", "The demo makes no sound.") }
        if engine.isActive {
            return L("Tiz ses çalıyor. Kediler ve köpekler duyar, rahatsız olurlarsa durdur.", "A high sound is playing. Cats and dogs hear it; stop if it bothers them.")
                + (engine.wallGaveWay ? L(" Duvar dinleme bu sırada durdu.", " Listening at the wall is paused meanwhile.") : "")
        }
        if engine.isMicrophoneDenied { return L("Sonar mikrofon izni olmadan çalışmaz.", "Sonar does not work without access to the microphone.") }
        return L("Başlatınca tiz bir ses çalar. Sen belki duymazsın, kediler ve köpekler duyar.", "Starting it plays a high sound. You may not hear it, cats and dogs do.")
    }
}

/// The main number, or a plain sentence saying why there is none.
struct SonarReadout: View {
    @ObservedObject var engine: SonarEngine
    let live: SonarLive
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .largeTitle) private var big: CGFloat = 60
    @ScaledMetric(relativeTo: .title) private var medium: CGFloat = 34

    private var title: String {
        switch engine.state {
        case .idle: L("Kapalı", "Off")
        case .calibrating: L("Odayı öğreniyor", "Learning the room")
        case .running: live.face?.target.map { SonarText.metres($0.range) + " m" } ?? (live.face?.reach == 0 ? L("Duyamıyor", "Cannot hear") : L("Hareket yok", "No movement"))
        case .paused: engine.isActive ? L("Şu an ölçmüyor", "Not measuring right now") : L("Durdu", "Stopped")
        case .unavailable: L("Çalışmıyor", "Not working")
        }
    }

    private var subtitle: String {
        switch engine.state {
        case .idle: return L("Hareket edenin telefona uzaklığını yankıdan ölçer.", "Measures from the echo how far away somebody moves.")
        case .calibrating: return L("Telefona dokunma, birkaç saniye kıpırdama.", "Do not touch the phone, keep still for a few seconds.")
        case .paused(let reason), .unavailable(let reason): return reason.text
        case .running:
            guard let face = live.face else { return "" }
            guard let t = face.target else {
                return face.reach == 0 ? L("Bu sessizlik bir şey söylemez.", "This silence says nothing.")
                    : SonarText.quiet(reach: face.reach) + L(". Daha uzağı için bir şey söylemez.", ". It says nothing about farther away.")
            }
            let s = SonarText.movement(t)
            return s.prefix(1).uppercased(with: AppLanguage.current.locale) + s.dropFirst()
        }
    }

    private var caution: String? {
        guard engine.state == .running, let face = live.face else { return nil }
        if !engine.isDemo, !engine.knowsStillness { return L("Telefonun sabit durduğu anlaşılamıyor. Ölçerken dokunma.", "Cannot tell whether the phone lies still. Do not touch it while measuring.") }
        if engine.isVolumeLow { return L("Telefonun sesi kısık. Ses tuşuyla yarının üstüne çıkar, yoksa yalnız çok yakını duyar.", "The phone’s volume is low. Turn it above half, or it only hears what is very close.") }
        if face.isRough { return L("Öğrenirken hareket vardı, sonuç kaba. Oda sakinken yeniden öğret.", "Something moved while it was learning, so the result is rough. Learn again when the room is quiet.") }
        if face.isNoisy { return L("Ortam gürültülü, uzaktaki hareketi kaçırabilir.", "It is noisy, so movement farther away may be missed.") }
        if face.louderThanCalibrated { return L("Ses artınca perde gibi küçük kıpırtılar da duyulur. Oda sakinken yeniden öğret.", "Louder sound also picks up small things like curtains. Learn again when the room is quiet.") }
        return nil
    }

    var body: some View {
        let isRunning = engine.state == .running, moving = isRunning && live.face?.target != nil
        let reach = isRunning ? live.face?.reach.map(SonarText.reach) : nil
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Sonar: hoparlör ve mikrofon", "Sonar: speaker and microphone")).font(.footnote).foregroundStyle(Theme.dim)
            Text(title).font(Theme.reading(moving ? big : medium))
                .foregroundStyle(moving ? Theme.motion : isRunning && live.face?.reach != 0 ? Theme.calm : Theme.text)
                .lineLimit(1).minimumScaleFactor(0.5)
                .frame(minHeight: big * 1.2, alignment: .leading)
            Text(subtitle).font(.title3).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if case .calibrating(let p) = engine.state { ProgressView(value: p).tint(Theme.calm).padding(.top, 4) }
            if let reach { Text(reach).font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true) }
            if let caution { Text(caution).font(.footnote).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true) }
        }
        .panel()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sonar")
        .accessibilityValue([title, subtitle, reach, caution].compactMap { $0 }.joined(separator: ". "))
        .accessibilityAddTraits(.updatesFrequently)
    }
}
#endif
