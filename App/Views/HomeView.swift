import SwiftUI
import Combine
import RadarKit

/// Canlı: what is measured now, one button, and when the pet was last heard or seen. Nothing here changes its height while
/// measuring, so nothing moves away under a finger.
struct HomeView: View {
    @EnvironmentObject private var app: AppModel
    @State private var showsSources = false

    var body: some View {
        Page("Duvar") {
            StatusCard(live: app.live) { showsSources = true }
            if !app.isDemo { MainAction() }
            InterruptedNote()
            StoreNotice(log: app.log, pets: app.pets)
            if app.hasUnfinishedScan, !app.isDemo {
                Notice(text: L("Röntgen taraması yarım kaldı.", "The X-ray scan is not finished.")) {
                    Button(L("Taramaya git", "Go to the scan")) { app.show(.xray) }.buttonStyle(.text)
                }
            }
            PetCards(pets: app.pets)
            if let home = app.home { PlanPanel(home: home, live: app.live, markers: app.markers) }
            if !app.isDemo, !app.controls.isMeasuring {
                Button { app.startDemo() } label: { Label(L("Demoyu izle", "Watch the demo"), systemImage: "play.circle") }
                    .buttonStyle(.text).frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $showsSources) { SourcesSheet(live: app.live).environmentObject(app) }
        .onAppear { if app.wantsSheet == "why" { app.wantsSheet = nil; showsSources = true } }
    }
}

// MARK: Status

/// The big reading. Every line keeps its place, also when it has nothing to say.
struct StatusCard: View {
    @ObservedObject var live: LiveReading
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    /// Switched off, as opposed to not getting any data.
    private var isIdle: Bool { live.picture.reading.status == .noReading && live.picture.reading.sensors.isEmpty }

    var body: some View {
        let r = live.picture.reading
        Button(action: open) {
            VStack(alignment: .leading, spacing: 5) {
                Text(isIdle ? L("Ölçmüyor", "Not measuring") : r.status.title).keepingLines(1, smallest: 0.5)
                    .font(Theme.reading(type.isAccessibilitySize ? 52 : 46)).foregroundStyle(isIdle ? Theme.dim : r.status.colour)
                Text(who(r)).keepingLines(type.isAccessibilitySize ? 2 : 1).font(.title3.weight(.medium))
                Text(isIdle ? L("Telefonu duvara daya ve elini çek.", "Lean the phone on the wall and let go.") : r.explanation)
                    .keepingLines(type.isAccessibilitySize ? 4 : 2, smallest: 0.85).foregroundStyle(Theme.dim)
                AgeLine(reading: isIdle ? nil : r)
                Divider().overlay(Theme.line).padding(.vertical, 6)
                HStack(spacing: 10) {
                    SourceLine(sensors: r.sensors)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.dim).accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .panel()
            .animation(.easeInOut(duration: 0.2), value: r.status)
            .animation(.easeInOut(duration: 0.2), value: isIdle)
        }
        .buttonStyle(Pressable())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityHint(L("Hangi sensörün ne ölçtüğünü gösterir.", "Shows what each sensor measures."))
    }

    /// "Salon · Kedi (kamera)"
    private func who(_ r: FusedReading) -> String {
        guard !isIdle else { return "" }
        return [live.picture.place?.text, r.seen.isEmpty ? nil : Words.list(r.seen.map(\.title))].compactMap(\.self).joined(separator: " · ")
    }
}

/// "Son veri: şimdi · Bu durum: 3 dk". Counts whole minutes, so it is drawn once a minute.
private struct AgeLine: View {
    let reading: FusedReading?
    var body: some View {
        TimelineView(.periodic(from: (reading?.since ?? 0).date, by: 60)) { _ in
            Text(line).keepingLines(1).font(.footnote).monospacedDigit().foregroundStyle(Theme.dim)
        }
    }
    private var line: String {
        guard let r = reading, let age = r.age else { return "" }
        let data = L("Son veri: \(Words.ago(age))", "Last data: \(Words.ago(age))")
        let lasted = Date.now.timeIntervalSinceReferenceDate - r.since
        guard r.status != .noReading, lasted >= 60 else { return data }
        return data + " · " + L("Bu durum: \(Words.duration((lasted / 60).rounded(.down) * 60))", "Like this for \(Words.duration((lasted / 60).rounded(.down) * 60))")
    }
}

/// Which sensors speak, in one line.
private struct SourceLine: View {
    let sensors: [SensorReading]
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        Group {
            if sensors.isEmpty {
                Text(L("Kaynak yok", "No source")).foregroundStyle(Theme.dim)
            } else if type.isAccessibilitySize {
                Text(Words.list(sensors.map(\.kind.title)))
            } else {
                HStack(spacing: 14) {
                    ForEach(sensors) { s in
                        HStack(spacing: 6) { SensorDot(sensor: s); Text(s.kind.title) }
                            .accessibilityElement(children: .ignore).accessibilityLabel("\(s.kind.title): \(s.shortWord)")
                    }
                }
            }
        }
        .keepingLines(type.isAccessibilitySize ? 2 : 1, smallest: 0.6).font(.subheadline.weight(.medium))
    }
}

/// Filled when the sensor counts.
struct SensorDot: View {
    let sensor: SensorReading
    var body: some View {
        Circle().fill(sensor.counts ? sensor.colour : .clear).stroke(sensor.colour, lineWidth: 1.5).frame(width: 8, height: 8).accessibilityHidden(true)
    }
}

/// Why the big word says what it says: every sensor with its own words, and the way to its screen.
struct SourcesSheet: View {
    @ObservedObject var live: LiveReading
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let r = live.picture.reading
        NavigationStack {
            Page(L("Neye dayanıyor?", "What is this based on?")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(r.status.title).font(Theme.reading(34)).foregroundStyle(r.status.colour)
                    if let place = live.picture.place { Text(place.text).font(.title3.weight(.medium)) }
                    if !r.seen.isEmpty { Text(Words.list(r.seen.map(\.title))).font(.title3) }
                    Text(r.explanation).foregroundStyle(Theme.dim)
                    if case .path = live.picture.place {
                        Text(L("Radyo yer bilmez: bu telefonla o cihaz arasındaki sinyal oynadı.", "Radio knows no place: the signal between this phone and that device wavered."))
                            .font(.footnote).foregroundStyle(Theme.dim)
                    }
                }.panel().accessibilityElement(children: .combine)
                if !r.sensors.isEmpty {
                    Rows {
                        ForEach(r.sensors) { s in
                            Button { dismiss(); app.show(Route(s.kind)) } label: { SensorRow(sensor: s) }.buttonStyle(Pressable())
                        }
                    }
                }
                Meanings()
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Bitti", "Done")) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.ink)
        .tint(Theme.calm)
    }
}

private struct SensorRow: View {
    let sensor: SensorReading
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            SensorDot(sensor: sensor)
            VStack(alignment: .leading, spacing: 2) {
                Text(sensor.kind.title).font(.body.weight(.medium))
                Text(sensor.word).font(.subheadline).foregroundStyle(sensor.colour == Theme.motion ? Theme.motion : Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.dim).accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, Theme.gutter).padding(.vertical, 12).frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

/// The four answers and what each one does not say.
struct Meanings: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Dört cevap", "The four answers")).font(.headline).accessibilityAddTraits(.isHeader)
            answer(.calm, L("Algılanan hareket yok. Biri sessizce oturuyor olabilir.", "No movement detected. Somebody may be sitting still."))
            answer(.motion, L("Güçlü bir sensör ya da birlikte iki sensör hareket gösteriyor.", "One strong sensor, or two together, show movement."))
            answer(.unsure, L("İşaret zayıf. İkinci bir yöntem aç.", "The sign is weak. Turn on a second method."))
            answer(.noReading, L("Veri gelmiyor. Sakin demek değildir.", "No data. That does not mean quiet."))
        }.panel()
    }
    private func answer(_ s: HomeStatus, _ line: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(s.title).font(.system(.title3, design: .rounded, weight: .medium)).foregroundStyle(s.colour)
            Text(line).font(.subheadline).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

// MARK: Action

/// One big button and one line under it. The line is always there, so the cards below stay where they are.
private struct MainAction: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let c = app.controls, passed = c.check?.isPassed == true
        VStack(spacing: 2) {
            Group {
                if c.isWallOn {
                    Button(L("Ölçümü durdur", "Stop measuring")) { app.stopMeasuring() }.buttonStyle(Wide(filled: false))
                } else if c.blockedBy != nil {
                    SettingsButton().buttonStyle(Wide())
                } else if passed {
                    Button(L("Ölçümü başlat", "Start measuring")) { app.startMeasuring() }.buttonStyle(Wide())
                } else {
                    Button(c.check == nil ? L("Duvarı test et", "Test the wall") : L("Duvarı yeniden test et", "Test the wall again")) { app.openWallCheck() }
                        .buttonStyle(Wide())
                }
            }
            Group {
                if c.isWallOn {
                    if passed { place } else {
                        Button(L("Bu duvar adımları iletiyor mu? Test et", "Does this wall carry steps? Test it")) { app.openWallCheck() }.buttonStyle(.text)
                    }
                } else if let permission = c.blockedBy {
                    Text(L("\(permission.title) izni kapalı. Duvar dinlenemez.", "\(permission.title) access is off. The wall cannot be measured.")).foregroundStyle(Theme.warn)
                } else if c.isMeasuring {
                    Button(L("Öbür ölçümleri durdur", "Stop the other readings")) { app.stopMeasuring() }.buttonStyle(.text)
                } else if passed { place } else {
                    Button(L("Test etmeden başlat", "Start without a test")) { app.startMeasuring() }.buttonStyle(.text)
                }
            }
            .font(.subheadline).multilineTextAlignment(.center)
            .lineLimit(type.isAccessibilitySize ? 2 : 1, reservesSpace: type.isAccessibilitySize).minimumScaleFactor(0.6)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
    }
    @ViewBuilder private var place: some View {
        if let check = app.controls.check {
            Text([L("Son test", "Last check"), check.place, check.date.day].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(Theme.dim)
        }
    }
}

// MARK: Notices

/// Guard mode ended without the user ending it: iOS stopped the app, or it died and says so at the next launch.
struct InterruptedNote: View {
    @EnvironmentObject private var guardian: GuardController
    @EnvironmentObject private var app: AppModel
    var body: some View {
        if let i = guardian.interruption, !app.isDemo {
            Notice(text: text(i)) { Button(L("Gördüm", "Got it")) { guardian.dismissInterruption() }.buttonStyle(.text) }
        }
    }
    private func text(_ i: GuardInterruption) -> String {
        let when = i.at.date.when
        return i.cause == .leftApp ? L("Uygulama ekrandan kalkınca evi dinleme durdu (\(when)).", "Guarding stopped when the app left the screen (\(when)).")
            : L("Evi dinleme yarıda kesildi. Son çalıştığı an: \(when). Telefon ya da uygulama kapanmış. Sonrası dinlenmedi.",
                "Guarding was cut short. Last sign of life: \(when). The phone or the app was shut down. It did not listen after that.")
    }
}

/// Rows that cannot be written, or old ones that could not be read.
struct StoreNotice: View {
    @ObservedObject var log: EventLog
    @ObservedObject var pets: PetJournal
    var body: some View {
        if let p = log.problem {
            Notice(text: p.text) { if log.canDismissProblem { Button(L("Gördüm", "Got it")) { log.dismissReadProblem() }.buttonStyle(.text) } }
        } else if let p = pets.problem {
            Notice(text: p.text) { if pets.canDismissProblem { Button(L("Gördüm", "Got it")) { pets.dismissReadProblem() }.buttonStyle(.text) } }
        }
    }
}

// MARK: Pets

/// "When did I last hear or see my pet?"
struct PetCards: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var pets: PetJournal
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            PetCard(pets: pets, source: .sound, isOn: app.controls.hears, isDenied: app.controls.isMicrophoneDenied, starts: startsListening) {
                if startsListening { app.startMeasuring() } else { open(.sound, app.controls.isMicrophoneDenied ? .settings : .contact) }
            }
            PetCard(pets: pets, source: .camera, isOn: app.controls.sees) { open(.camera, .link) }
        }
    }
    /// Nothing heard yet and nobody listens: hearing a pet needs no wall check, so one tap is enough.
    private var startsListening: Bool {
        let c = app.controls
        return !app.isDemo && !c.isWallOn && !c.isMicrophoneDenied && c.blockedBy == nil && pets.last(source: .sound) == nil
    }
    private func open(_ source: NamedSubject.Source, _ route: Route) {
        if pets.last(source: source) == nil { app.show(route) } else { app.showDiary(.pets) }
    }
}

private struct PetCard: View {
    @ObservedObject var pets: PetJournal
    let source: NamedSubject.Source
    /// Something is listening or watching right now; otherwise silence means nothing.
    let isOn: Bool
    /// Not allowed by the user.
    var isDenied = false
    /// A tap starts to listen.
    var starts = false
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 5) {
                Label(source == .sound ? L("Son duyulan", "Last heard") : L("Son görülen", "Last seen"), systemImage: source == .sound ? "waveform" : "video")
                    .font(.subheadline).foregroundStyle(Theme.dim).lineLimit(1).minimumScaleFactor(0.7)
                // The journal does not publish while a pet simply stays, so the age is looked up.
                TimelineView(.periodic(from: .now, by: 5)) { t in
                    let m = pets.last(source: source)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(m.map { Words.ago(max(0, t.date.timeIntervalSinceReferenceDate - $0.last)) } ?? L("Henüz yok", "Not yet"))
                            .keepingLines(1, smallest: 0.6).font(.system(.title2, design: .rounded, weight: .medium)).monospacedDigit()
                            .foregroundStyle(m == nil ? Theme.dim : Theme.text)
                        Text(m.map { pets.line($0, at: t.date) } ?? help).keepingLines(2, smallest: 0.75).font(.subheadline).foregroundStyle(m == nil ? Theme.dim : Theme.text)
                    }
                }
                HStack(spacing: 6) {
                    if starts { Image(systemName: "play.fill").font(.caption2).accessibilityHidden(true) }
                    else { Circle().fill(isOn ? Theme.calm : .clear).stroke(isOn ? Theme.calm : Theme.dim, lineWidth: 1.5).frame(width: 7, height: 7).accessibilityHidden(true) }
                    Text(state).keepingLines(1)
                }
                .font(starts ? .footnote.weight(.semibold) : .footnote).foregroundStyle(isOn || starts ? Theme.calm : isDenied ? Theme.warn : Theme.dim)
            }
            .multilineTextAlignment(.leading)
            .panel()
        }
        .buttonStyle(Pressable())
        .accessibilityElement(children: .combine)
    }
    private var help: String {
        switch (source, isOn) {
        case (.sound, false) where starts: L("Kedi ve köpek sesi. Duvar testi gerekmez.", "Meows and barks. No wall check needed.")
        case (.sound, _): L("Miyavlama ve havlamayı tanır.", "Recognises meows and barks.")
        case (.camera, true): L("Kamera henüz hayvan görmedi.", "The camera has seen no pet yet.")
        case (.camera, false): L("İkinci bir telefon gerekir.", "Needs a second phone.")
        }
    }
    private var state: String {
        switch (source, isOn) {
        case (.sound, true): L("Dinliyor", "Listening")
        case (.sound, false) where starts: L("Dinlemeye başla", "Start listening")
        case (.sound, false): isDenied ? L("Mikrofon izni kapalı", "Microphone is off") : L("Dinlemiyor", "Not listening")
        case (.camera, true): L("İzliyor", "Watching")
        case (.camera, false): L("İzlemiyor", "Not watching")
        }
    }
}

extension PetJournal {
    /// "Kedi · 2 kez" and under it "Köpek: 47 dk önce": the neighbour's dog must not hide when the cat was last heard.
    func line(_ m: PetMoment, at now: Date) -> String {
        let first = m.source == .sound ? "\(m.subject.title) · " + L("\(m.count) kez", Words.count(m.count, "time"))
            : [m.subject.title, m.roomName].compactMap(\.self).joined(separator: " · ")
        let other = last(subject: m.subject == .cat ? .dog : .cat, source: m.source)
        return [first, other.map { "\($0.subject.title): \(Words.ago(max(0, now.timeIntervalSinceReferenceDate - $0.last)))" }]
            .compactMap(\.self).joined(separator: "\n")
    }
}
