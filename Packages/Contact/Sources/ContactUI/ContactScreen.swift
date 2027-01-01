#if os(iOS)
import SwiftUI
import UIKit
import ContactCore
import RadarKit

public struct ContactScreen: View {
    @ObservedObject private var engine: ContactEngine
    private let onTestWall: (() -> Void)?
    @State private var isTesting = false

    /// - Parameter onTestWall: opens the wall check in the shell's own way. Without it the screen opens one itself.
    public init(engine: ContactEngine, onTestWall: (() -> Void)? = nil) { self.engine = engine; self.onTestWall = onTestWall }

    public var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if engine.isDemo { DemoNotice() }
                ReadingPanel(engine: engine, face: engine.face)
                if let store = engine.checks, !engine.isDemo {
                    WallPanel(engine: engine, store: store) { if let onTestWall { onTestWall() } else { isTesting = true } }
                }
                if !isRunning { SetupPanel(face: engine.face) }
                TracePanel(live: engine.live)
                SoundsPanel(engine: engine)
                if isRunning { SetupPanel(face: engine.face) }
            }
            .padding(Theme.gutter)
        }
        .background(Theme.ink.ignoresSafeArea())
        .foregroundStyle(Theme.text)
        .safeAreaInset(edge: .bottom) { control }
        .fullScreenCover(isPresented: $isTesting) {
            if let store = engine.checks { WallCheckView(engine: engine, store: store) { isTesting = false } }
        }
    }

    private var isRunning: Bool { engine.state == .running }
    private var needsMotion: Bool { if case .unavailable = engine.state { MotionHub.shared.needsPermission } else { false } }

    private var control: some View {
        Group {
            if engine.isWanted, needsMotion, let url = URL(string: UIApplication.openSettingsURLString) {
                // Nothing runs that could be stopped, and nothing will until iOS allows it.
                Link(destination: url) { Text(L("Ayarlar’ı aç", "Open Settings")) }.buttonStyle(WideButton())
            } else {
                Button { if engine.isWanted { engine.stop() } else { engine.start() } } label: {
                    Text(engine.isWanted ? L("Durdur", "Stop") : L("Dinlemeye başla", "Start listening"))
                }
                .buttonStyle(WideButton(isMain: !engine.isWanted))
            }
        }
        .padding(.horizontal, Theme.gutter).padding(.vertical, 8)
        .background(Theme.ink)
    }
}

/// The one big button of a screen, or the quieter one beside it.
struct WideButton: ButtonStyle {
    var isMain = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).multilineTextAlignment(.center)
            .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(isMain ? Theme.ink : Theme.text)
            .background(isMain ? Theme.calm : Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Rectangle())
    }
}

extension ContactReadout.Tone {
    var color: Color {
        switch self { case .off: Theme.dim; case .calm: Theme.calm; case .motion: Theme.motion; case .unsure: Theme.text; case .problem: Theme.warn }
    }
}

/// Opens this app's page in Settings.
struct SettingsLink: View {
    var body: some View {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            Link(destination: url) {
                Text(L("Ayarlar’ı aç", "Open Settings")).font(.footnote.weight(.semibold)).foregroundStyle(Theme.calm).frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
        }
    }
}

// MARK: Main reading

private struct ReadingPanel: View {
    @ObservedObject var engine: ContactEngine
    @ObservedObject var face: ContactFace
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 40

    var body: some View {
        let r = face.readout
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                Text(r.caption.text).font(.subheadline).foregroundStyle(Theme.dim)
                Text(r.value.text).font(Theme.reading(size)).foregroundStyle(r.tone.color).minimumScaleFactor(0.4).lineLimit(1)
                // Room for the longest text, so that nothing below jumps.
                ZStack(alignment: .topLeading) {
                    Text(" \n \n ").hidden()
                    Text(r.note.text).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                }
                .font(.body)
            }
            .contentTransition(.opacity).animation(.easeInOut(duration: 0.2), value: r.value)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
            ZStack(alignment: .leading) {
                Text(r.source.isEmpty ? " " : r.source.text).font(.footnote).foregroundStyle(Theme.dim).accessibilityHidden(r.source.isEmpty)
                if let p = face.progress {
                    ProgressView(value: p).tint(Theme.calm).accessibilityLabel(L("Sessizliği öğreniyor", "Learning what quiet is"))
                }
            }
            if !r.limit.isEmpty { Text(r.limit.text).font(.footnote).foregroundStyle(Theme.warn) }
            if let note = engine.microphoneNote {
                Text(note).font(.footnote).foregroundStyle(Theme.warn)
                if engine.isMicrophoneDenied { SettingsLink() }
            }
        }
        .panel()
    }
}

// MARK: This wall

/// Where the phone stands and what is known about that spot.
private struct WallPanel: View {
    @ObservedObject var engine: ContactEngine
    @ObservedObject var store: WallCheckStore
    let test: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(L("Bu duvar", "This wall")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                if !store.places.isEmpty { chooser }
            }
            if let c = engine.check {
                Text(c.verdict.title).foregroundStyle(c.verdict.color)
                Text(c.verdict.meaning + " " + L("Test: ", "Checked: ") + c.date.formatted(.dateTime.day().month().locale(AppLanguage.current.locale)))
                    .font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L("Bu duvardan adım duyulup duyulmadığı bilinmiyor. Test edilene kadar sessizlik “Sakin” sayılmaz.",
                       "It is not known whether steps can be heard through this wall. Until it is tested, silence does not count as “Quiet”."))
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            Button(action: test) {
                Text(engine.check == nil ? L("Duvarı test et", "Test the wall") : L("Yeniden test et", "Test again"))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.calm).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .panel()
    }

    private var name: String { engine.place == "" ? L("Yeni yer", "New spot") : engine.check?.place ?? engine.place ?? "" }

    private var chooser: some View {
        Menu {
            ForEach(store.places, id: \.self) { p in
                Button { engine.place = p } label: { if p == engine.check?.place { Label(p, systemImage: "checkmark") } else { Text(p) } }
            }
            Button { engine.place = "" } label: { Label(L("Yeni yer", "New spot"), systemImage: "plus") }
        } label: {
            HStack(spacing: 4) {
                Text(name).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .font(.subheadline).foregroundStyle(Theme.dim).frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(L("Telefonun yeri", "Where the phone stands"))
        .accessibilityValue(name)
    }
}

// MARK: Trace

private struct TracePanel: View {
    /// Nothing but the two lanes changes ten times a second.
    let live: ContactLive

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Titreşim", "Vibration")).font(.caption).foregroundStyle(Theme.dim)
            LiveLane(live: live, value: \.vibration, own: .vibration)
            Text(L("Mikrofon, 20–400 Hz", "Microphone, 20–400 Hz")).font(.caption).foregroundStyle(Theme.dim)
            LiveLane(live: live, value: \.sound, own: .sound)
            HStack { Text(Words.ago(ContactPipeline.traceSeconds)); Spacer(); Text(Words.ago(0)) }.font(.caption2).foregroundStyle(Theme.dim)
            Text(L("Kesik çizgi algılama eşiği. Dolu işaret: iki sensör de yakaladı. Boş işaret: yalnız biri. Kısa çizgi: ancak ritimle seçilen hafif darbe.",
                   "Dashed line: detection threshold. Filled mark: both sensors caught it. Empty mark: only one. Short line: a faint knock that shows only in the rhythm."))
                .font(.caption).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }
        .panel()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Son \(Int(ContactPipeline.traceSeconds)) saniyenin izi", "Trace of the last \(Int(ContactPipeline.traceSeconds)) seconds"))
        .accessibilityHint(L("Sonucu yukarıdaki metin söyler.", "The text above says what it means."))
    }
}

private struct LiveLane: View {
    @ObservedObject var live: ContactLive
    let value: KeyPath<TraceBin, Float?>
    let own: ImpulseSource
    @ScaledMetric(relativeTo: .caption) private var height: CGFloat = 84

    var body: some View {
        let s = live.snapshot
        TraceLane(trace: s.trace, impulses: s.impulses, faint: own == .vibration ? s.faintBeats : [], end: s.time, value: value, own: own).frame(height: min(height, 130))
    }
}

/// Envelope mirrored around the middle line, like a seismograph drum. Height is dB over the quiet level.
private struct TraceLane: View {
    let trace: [TraceBin]
    let impulses: [Impulse]
    let faint: [Double]
    let end: Double
    let value: KeyPath<TraceBin, Float?>
    let own: ImpulseSource
    /// Multiples of the threshold that fill the lane.
    private let full: CGFloat = 3
    private let markRoom: CGFloat = 12

    var body: some View {
        Canvas { context, size in
            let half = (size.height - markRoom) / 2, middle = markRoom + half
            var axis = Path()
            axis.move(to: CGPoint(x: 0, y: middle)); axis.addLine(to: CGPoint(x: size.width, y: middle))
            context.stroke(axis, with: .color(Theme.line), lineWidth: 1)
            var threshold = Path()
            for y in [middle - half / full, middle + half / full] {
                threshold.move(to: CGPoint(x: 0, y: y)); threshold.addLine(to: CGPoint(x: size.width, y: y))
            }
            context.stroke(threshold, with: .color(Theme.line), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
            guard !trace.isEmpty else { return }

            let step = size.width / CGFloat(trace.count)
            var calm = Path(), loud = Path(), blind = Path()
            for (i, bin) in trace.enumerated() {
                let x = CGFloat(i) * step
                if bin.handled { blind.addRect(CGRect(x: x, y: markRoom, width: step + 0.5, height: size.height - markRoom)) }
                guard let v = bin[keyPath: value] else { continue }
                let h = max(0.5, min(1, CGFloat(v) / full) * half)
                let bar = CGRect(x: x, y: middle - h, width: max(1, step * 0.7), height: 2 * h)
                if v >= 1 { loud.addRect(bar) } else { calm.addRect(bar) }
            }
            context.fill(blind, with: .color(Theme.line.opacity(0.45)))
            context.fill(calm, with: .color(Theme.calm.opacity(0.75)))
            context.fill(loud, with: .color(Theme.motion))

            // Bins are aligned to multiples of their duration; the last one contains `end`.
            let origin = ((end / TraceBin.duration).rounded(.down) + 1 - Double(trace.count)) * TraceBin.duration
            func x(_ time: Double) -> CGFloat { CGFloat((time - origin) / TraceBin.duration) * step }
            for impulse in impulses where impulse.source == own || impulse.source == .both {
                let dot = Path(ellipseIn: CGRect(x: x(impulse.time) - 3.5, y: 1, width: 7, height: 7))
                if impulse.source == .both { context.fill(dot, with: .color(Theme.motion)) }
                else { context.stroke(dot, with: .color(Theme.motion), lineWidth: 1.5) }
            }
            for time in faint { context.fill(Path(CGRect(x: x(time) - 0.75, y: 1, width: 1.5, height: 7)), with: .color(Theme.motion)) }
        }
    }
}

// MARK: Sounds

private struct SoundsPanel: View {
    @ObservedObject var engine: ContactEngine
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Ev sesleri", "Household sounds")).font(.headline).accessibilityAddTraits(.isHeader)
            if !engine.recognisesSounds {
                Text(L("Sesler şu an tanınamıyor. Yeniden deneniyor.", "Sounds cannot be recognised right now. Trying again.")).foregroundStyle(Theme.warn)
            } else if engine.sounds.entries.isEmpty {
                Text(L("Henüz tanınan bir ses yok.", "No sound recognised yet.")).foregroundStyle(Theme.dim)
            }
            ForEach(engine.sounds.entries.prefix(8)) { entry in
                (type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline))) {
                    Text(entry.sound.title).foregroundStyle(entry.sound.family == .smoke ? Theme.warn : Theme.text)
                    if !type.isAccessibilitySize { Spacer(minLength: 12) }
                    Text(entry.last, format: .dateTime.hour().minute().second()).monospacedDigit().foregroundStyle(Theme.dim)
                }
                .accessibilityElement(children: .combine)
            }
            Text(L("Kaynak: mikrofon. Ses bu odadan da gelmiş olabilir. Konuşmalar ve listede olmayan sesler atılır, hiçbir ses kaydedilmez.",
                   "Source: microphone. A sound may also come from this room. Speech and sounds outside the list are dropped, and no sound is ever recorded."))
                .font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }
        .panel()
        .environment(\.locale, AppLanguage.current.locale)
    }
}

// MARK: Setup

private struct SetupPanel: View {
    @ObservedObject var face: ContactFace

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Telefonu yerleştir", "Place the phone")).font(.headline).accessibilityAddTraits(.isHeader)
            if face.isLyingFlat {
                Text(L("Telefon yatık duruyor. Arkasını duvara yasla.", "The phone lies flat. Lean its back on the wall.")).foregroundStyle(Theme.warn)
            }
            PlacingSteps()
        }
        .font(.subheadline)
        .panel()
    }
}

/// How the phone has to stand, also on the first page of the wall check.
struct PlacingSteps: View {
    var body: some View {
        NumberedLines([
            L("Kılıfı çıkar.", "Take off the case."),
            L("Telefonu yere koy, arkasını duvara yasla. Üst kenarı duvara değsin, kaymasın.",
              "Stand the phone on the floor and lean its back on the wall. Its top edge touches the wall and does not slip."),
            L("Elini çek ve otur. Bu taraftaki adımlar da duvara geçer.", "Let go and sit down. Steps on this side reach the wall too."),
        ])
    }
}

struct NumberedLines: View {
    let lines: [String]
    init(_ lines: [String]) { self.lines = lines }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lines.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(i + 1)").monospacedDigit().foregroundStyle(Theme.calm)
                    Text(lines[i]).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}
#endif
