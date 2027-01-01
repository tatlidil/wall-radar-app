#if os(iOS)
import SwiftUI
import UIKit
import RadarKit
import RadioCore

public struct RadioScreen: View {
    @ObservedObject var engine: RadioEngine
    @State private var picking = false
    /// Read so that a change of language redraws the texts.
    @Environment(\.locale) private var locale
    public init(engine: RadioEngine) { self.engine = engine }

    public var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if engine.isDemo { DemoNotice() }
                QuestionPanel(engine: engine, live: engine.live)
                ReadingPanel(engine: engine, live: engine.live) { picking = true }
                DevicesPanel(engine: engine, live: engine.live) { picking = true }
                Text(L("Bu bir konum değil: telefonla cihaz arasındaki yolun yakınında bir şeyin kıpırdadığını gösterir. Duvarın iki yanındaki hareketi ayırt edemez.",
                       "This is not a location: it shows that something moved near the path between the phone and a device. It cannot tell on which side of the wall."))
                    .font(.footnote).foregroundStyle(Theme.dim).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
            }
            .padding(Theme.gutter)
        }
        .background(Theme.ink.ignoresSafeArea())
        .foregroundStyle(Theme.text)
        .safeAreaInset(edge: .bottom) { control }
        .sheet(isPresented: $picking) { DevicePicker(engine: engine, live: engine.live) }
    }

    /// One main step at a time. "Kapat" or "Vazgeç" beside it whenever radio is on but something else comes first.
    private var control: some View {
        VStack(spacing: 4) {
            if engine.book.emitters.isEmpty {
                PrimaryButton(L("Cihaz seç", "Choose devices")) { picking = true }
                if engine.isWanted { cancel }
            } else if !engine.isWanted {
                PrimaryButton(L("Ölçmeye başla", "Start measuring")) { engine.start() }
            } else if engine.needsSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                Link(destination: url) { PrimaryLabel(L("Ayarlar’ı aç", "Open Settings"), isMain: true) }
                cancel
            } else if case .unavailable = engine.state {
                PrimaryButton(L("Yeniden dene", "Try again")) { engine.stop(); engine.start() }
                cancel
            } else {
                PrimaryButton(engine.isBluetoothOff ? L("Vazgeç", "Cancel") : L("Durdur", "Stop"), isMain: false) { engine.stop() }
            }
        }
        .padding(.horizontal, Theme.gutter).padding(.vertical, 8)
        .background(Theme.ink)
    }

    private var cancel: some View {
        Button(L("Vazgeç", "Cancel")) { engine.stop() }
            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.dim).frame(maxWidth: .infinity, minHeight: 44)
    }
}

private struct PrimaryLabel: View {
    let title: String, isMain: Bool
    init(_ title: String, isMain: Bool) { self.title = title; self.isMain = isMain }
    var body: some View {
        Text(title).font(.headline).multilineTextAlignment(.center).padding(.horizontal, 12).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(isMain ? Theme.ink : Theme.text)
            .background(isMain ? Theme.calm : Theme.panel, in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
    }
}

private struct PrimaryButton: View {
    let title: String, isMain: Bool, action: () -> Void
    init(_ title: String, isMain: Bool = true, action: @escaping () -> Void) { self.title = title; self.isMain = isMain; self.action = action }
    var body: some View { Button(action: action) { PrimaryLabel(title, isMain: isMain) }.buttonStyle(.plain) }
}

/// A device seems to be back under a new identifier.
private struct QuestionPanel: View {
    @ObservedObject var engine: RadioEngine
    let live: RadioLive
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        if let q = live.face?.question, let e = engine.book.emitter(q.old) {
            VStack(alignment: .leading, spacing: 10) {
                Text(RadioWording.question(e)).fixedSize(horizontal: false, vertical: true)
                let row = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 20))
                row {
                    Button(L("Evet, aynı cihaz", "Yes, same device")) { engine.confirm(q) }.foregroundStyle(Theme.calm)
                    Button(L("Hayır", "No")) { engine.refuse(q) }.foregroundStyle(Theme.text)
                }
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }
            .panel()
        }
    }
}

private struct ReadingPanel: View {
    @ObservedObject var engine: RadioEngine
    let live: RadioLive
    let choose: () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var type
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 52

    var body: some View {
        let r = text, phase = live.face?.phase
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text(r.caption).font(.subheadline).foregroundStyle(Theme.dim)
                Text(r.value).font(Theme.reading(size)).foregroundStyle(r.color).minimumScaleFactor(0.5).lineLimit(1)
                Text(r.note).font(.body).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)

            if case .calibrating(let p) = engine.state {
                ProgressView(value: p).tint(Theme.calm).accessibilityLabel(L("Sakin hâl öğreniliyor", "Learning what quiet looks like"))
            }
            let steps = engine.state == .running ? [] : phase.map(RadioWording.remedies) ?? []
            if !steps.isEmpty {
                row {
                    ForEach(steps, id: \.self) { step in
                        Button { step == .learnAgain ? engine.recalibrate() : choose() } label: {
                            Text(step.title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.calm)
                                .frame(minHeight: 44).padding(.trailing, 12).contentShape(Rectangle())
                        }
                    }
                }
            }
            if engine.state == .running, let face = live.face {
                TraceLine(live: live, id: nil).frame(height: 88)
                row {
                    Text(L("Son 1 dakika, çizgi: eşik", "Last minute, line: threshold"))
                    if !type.isAccessibilitySize { Spacer(minLength: 0) }
                    Text(L("Kaynak: Bluetooth, \(face.linksUsed) cihaz", "Source: Bluetooth, \(Words.count(face.linksUsed, "device"))"))
                }
                .font(.footnote).foregroundStyle(Theme.dim)
                if face.minutes >= 10 {
                    Text(L("\(face.minutes) dakikadır sürüyor. Eşya ya da cihaz taşındıysa yeniden ölç.", "Going on for \(face.minutes) minutes. If furniture or a device was moved, learn again."))
                        .font(.footnote).foregroundStyle(Theme.warn)
                }
            }
            if phase == .running {
                Button { engine.recalibrate() } label: {
                    Text(L("Yeniden ölç", "Learn again")).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.calm)
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                    .accessibilityHint(L("60 saniye kimsenin hareket etmemesi gerekir", "Nobody may move for 60 seconds"))
            }
        }
        .panel()
    }

    private var row: AnyLayout {
        type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
    }

    private var text: (caption: String, value: String, note: String, color: Color) {
        let radio = L("Radyo", "Radio"), none = L("Ölçüm yok", "No reading"), paths = L("Radyo yollarında", "On the radio paths")
        let learning = L("Sakin hâl öğreniliyor", "Learning what quiet looks like")
        if engine.book.emitters.isEmpty {
            return (radio, L("Cihaz yok", "No device"), L("Önce evinde duran Bluetooth cihazlarını seç: televizyon, hoparlör, lamba.", "First choose Bluetooth devices that stay in your home: TV, speaker, lamp."), Theme.dim)
        }
        switch engine.state {
        case .idle: return (radio, L("Kapalı", "Off"), L("Başlat, sonra telefonu bırak.", "Start it, then put the phone down."), Theme.dim)
        case .unavailable(let why): return (none, L("Çalışmıyor", "Not working"), why.text, Theme.warn)
        case .paused(let why):
            if engine.isBluetoothOff { return (none, L("Bluetooth kapalı", "Bluetooth is off"), why.text, Theme.warn) }
            if case .cannotLearn = live.face?.phase { return (none, L("Öğrenilemedi", "Could not learn"), why.text, Theme.warn) }
            return (none, L("Duraklatıldı", "Paused"), why.text, Theme.warn)
        case .calibrating(let p):
            if case .calibrating(_, true) = live.face?.phase {
                return (learning, L("Bekliyor", "Waiting"), L("Sinyaller henüz sakinleşmedi. Kimse hareket etmesin.", "The signals have not settled yet. Nobody should move."), Theme.calm)
            }
            let left = Int((60 * (1 - p)).rounded(.up))
            return (learning, L("\(left) sn", "\(left) s"), L("Telefonu bırak, 60 saniye kimse hareket etmesin.", "Put the phone down and let nobody move for 60 seconds."), Theme.calm)
        case .running: break
        }
        guard let f = live.face, f.linksUsed > 0 else {
            return (none, L("Sinyal az", "Few signals"), L("Şu an kullanılabilen cihaz yok. Aşağıdaki listeye bak.", "No device can be used right now. See the list below."), Theme.warn)
        }
        guard f.detected else {
            if let e = engine.book.emitter(f.changed) {
                return (paths, L("Düzey değişti", "Level changed"), L("\(e.title) sinyali yeni bir düzeyde sabit. Yolda biri duruyor ya da bir eşya, bir kapı yer değiştirmiş olabilir.",
                                                                    "The signal of \(e.title) is steady at a new level. Somebody may be standing in the path, or furniture or a door was moved."), Theme.text)
            }
            return (paths, L("Sakin", "Quiet"), L("Kıpırdamadan duran biri görünmez.", "Somebody sitting still does not show."), Theme.calm)
        }
        let movement = L("Hareket", "Movement")
        guard let e = engine.book.emitter(f.strongest) else {
            return (paths, movement, L("Birkaç cihazın sinyali birden dalgalandı.", "The signals of several devices fluctuated at once."), Theme.motion)
        }
        let place = engine.book.room(e.roomID).map { " (\($0.name))" } ?? ""
        return (paths, movement, L("En çok: telefon ile \(e.title)\(place) arası.", "Most of all between the phone and \(e.title)\(place)."), Theme.motion)
    }
}

private struct DevicesPanel: View {
    @ObservedObject var engine: RadioEngine
    let live: RadioLive
    var edit: () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let book = engine.book, rows = live.face?.rows ?? []
        VStack(alignment: .leading, spacing: 18) {
            let head = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout())
            head {
                Text(L("İzlenen cihazlar", "Watched devices")).font(.headline)
                if !type.isAccessibilitySize { Spacer() }
                if !engine.isDemo, !book.emitters.isEmpty { Button(L("Düzenle", "Edit"), action: edit).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.calm).frame(minHeight: 44) }
            }
            if book.emitters.isEmpty {
                Text(L("Duvarın arkasında kalan cihazlar en işe yarayanlardır.", "Devices behind the wall are the most useful ones.")).font(.subheadline).foregroundStyle(Theme.dim)
            }
            ForEach(book.emitters) { e in
                DeviceRow(emitter: e, room: book.room(e.roomID)?.name, row: rows.first { $0.id == e.id }, live: live, language: .current).equatable()
            }
        }
        .panel()
    }
}

private struct DeviceRow: View, @MainActor Equatable {
    let emitter: RadioEmitter
    let room: String?
    let row: RadioRow?
    let live: RadioLive
    let language: AppLanguage

    static func == (a: DeviceRow, b: DeviceRow) -> Bool {
        a.emitter == b.emitter && a.room == b.room && a.row == b.row && a.language == b.language
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // One line when it fits, otherwise the strength moves below the name.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { title; Spacer(); level }
                VStack(alignment: .leading, spacing: 2) { title; level }
            }
            TraceLine(live: live, id: emitter.id).frame(height: 36)
            if let row {
                Text(RadioWording.status(row)).font(.footnote)
                    .foregroundStyle(row.isMoving ? Theme.motion : row.isGood ? Theme.dim : Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var title: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) { names }.fixedSize()
            VStack(alignment: .leading, spacing: 2) { names }
        }
    }
    @ViewBuilder private var names: some View {
        Text(emitter.title).font(.subheadline.weight(.semibold))
        if let room { Text(room).font(.subheadline).foregroundStyle(Theme.dim) }
    }
    @ViewBuilder private var level: some View {
        if let level = row?.level { Text(verbatim: "−\(-level) dBm").font(.footnote.monospacedDigit()).foregroundStyle(Theme.dim) }
    }
}

/// The only view that is redrawn with every value.
private struct TraceLine: View {
    let live: RadioLive
    /// nil = all devices together
    let id: UUID?
    var body: some View { Sparkline(values: id.map { live.traces.links[$0] ?? [] } ?? live.traces.all).accessibilityHidden(true) }
}

/// Last minute, newest on the right, threshold in the middle. Gaps where nothing was measured.
struct Sparkline: View {
    let values: [Double?]

    var body: some View {
        Canvas { context, size in
            var middle = Path()
            middle.move(to: CGPoint(x: 0, y: size.height / 2)); middle.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            context.stroke(middle, with: .color(Theme.line), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            let step = size.width / CGFloat(RadioTraces.kept - 1), start = RadioTraces.kept - values.count
            func point(_ i: Int, _ v: Double) -> CGPoint { CGPoint(x: CGFloat(start + i) * step, y: 1 + (1 - v) * (size.height - 2)) }
            var calm = Path(), motion = Path()
            for i in values.indices.dropFirst() {
                guard let a = values[i - 1], let b = values[i] else { continue }
                var p = Path()
                p.move(to: point(i - 1, a)); p.addLine(to: point(i, b))
                if max(a, b) >= 0.5 { motion.addPath(p) } else { calm.addPath(p) }
            }
            let style = StrokeStyle(lineWidth: 1.5, lineCap: .round)
            context.stroke(calm, with: .color(Theme.calm), style: style)
            context.stroke(motion, with: .color(Theme.motion), style: style)
        }
    }
}
#endif
