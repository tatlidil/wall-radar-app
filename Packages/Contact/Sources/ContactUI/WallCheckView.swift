#if os(iOS)
import Combine
import SwiftUI
import ContactCore
import RadarKit

/// Tries out whether steps next door reach the phone at this spot. Fills the whole screen and guides from step to step.
/// Starts the wall sensor if needed and leaves it as it was.
public struct WallCheckView: View {
    @StateObject private var model: WallCheckModel
    private let onDone: () -> Void

    /// - Parameter onDone: the user has finished or given up; a finished check is in `store` by then. Demo results are not kept.
    public init(engine: ContactEngine, store: WallCheckStore, onDone: @escaping () -> Void) {
        _model = StateObject(wrappedValue: WallCheckModel(engine: engine, store: store))
        self.onDone = onDone
    }

    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var type

    public var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.isDemo { DemoNotice() }
                    page
                }
                .frame(maxWidth: 560, alignment: .leading)
                .padding(Theme.gutter)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(page.key)
            .transition(.opacity)
            VStack(spacing: 8) { buttons }
                .frame(maxWidth: 560).padding(.horizontal, Theme.gutter).padding(.vertical, 8)
        }
        .animation(.easeInOut(duration: 0.2), value: page.key)
        .background(Theme.ink.ignoresSafeArea())
        .foregroundStyle(Theme.text)
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
        .onChange(of: scene) { if scene == .active { model.appear() } else if scene == .background { model.change { $0.leave() } } }
        .onChange(of: page.key) { announce() }
    }

    private var page: Page { Page(model: model, face: model.face) }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Duvar testi", "Wall check")).font(.headline)
                HStack(spacing: 5) {
                    ForEach(0..<Page.count, id: \.self) { i in
                        Capsule().fill(i <= page.number ? Theme.calm : Theme.line).frame(width: 22, height: 4)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("Duvar testi, adım \(page.number + 1) / \(Page.count)", "Wall check, step \(page.number + 1) of \(Page.count)"))
            .accessibilityAddTraits(.isHeader)
            Spacer()
            Button { close() } label: {
                Text(model.face.step == .result ? L("Kapat", "Close") : L("Vazgeç", "Cancel")).fixedSize().foregroundStyle(Theme.dim).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Theme.gutter).padding(.vertical, 8)
    }

    // MARK: Buttons

    @ViewBuilder private var buttons: some View {
        let f = model.face
        if f.interruption != nil {
            Button(L("Yürüyüşü tekrarla", "Repeat the walk")) { model.change { $0.repeatWalk() } }.buttonStyle(WideButton())
        } else {
            switch f.step {
            case .place:
                if f.readiness.isLyingFlat, f.readiness.isStill {
                    Button(L("Yatık kalsın, zemini dene", "Leave it flat and try the floor")) { model.change { $0.acceptLyingFlat() } }.buttonStyle(WideButton(isMain: false))
                }
            case .knocks:
                // Room is kept for the buttons, so that nothing jumps; at the largest sizes the text needs it more.
                if f.isWaitingLong || !type.isAccessibilitySize { (type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))) {
                    Button(L("Baştan say", "Count again")) { model.change { $0.repeatKnocks() } }.buttonStyle(WideButton(isMain: false))
                    Button(L("Böyle devam et", "Go on like this")) { model.change { $0.skipKnocks() } }.buttonStyle(WideButton(isMain: f.isWaitingLong))
                }
                .opacity(f.isWaitingLong ? 1 : 0).disabled(!f.isWaitingLong).accessibilityHidden(!f.isWaitingLong) }
            case .briefing:
                Button(L("Süreyi başlat", "Start the countdown")) { model.change { $0.start() } }.buttonStyle(WideButton())
            case .result:
                Button(model.isDemo ? L("Bitti", "Done") : L("Kaydet", "Save")) { model.save(); close() }.buttonStyle(WideButton())
                Button(L("Yeniden test et", "Test again")) { model.restart() }.buttonStyle(WideButton(isMain: false))
            case .learning, .travel, .walk, .still: EmptyView()
            }
        }
    }

    private func close() { model.disappear(); onDone() }

    /// VoiceOver speaks through this phone's speaker, so it keeps silent while the wall is measured.
    private func announce() {
        guard [.place, .knocks, .briefing, .result].contains(model.face.step) || model.face.interruption != nil else { return }
        AccessibilityNotification.ScreenChanged().post()
    }
}

// MARK: Model

@MainActor final class WallCheckModel: ObservableObject {
    /// Everything on the screen. Published only when something of it changes.
    struct Face: Equatable {
        var step = WallCheckRun.Step.place
        var interruption: WallCheckRun.Interruption?
        var readiness = WallCheckRun.Readiness()
        var progress = 0.0
        var isLearningAgain = false, isWaitingLong = false
        var tapsFelt = 0, tapsHeard = 0
        var secondsLeft: Int?
        var walkedFelt = 0, walkedHeard = 0
        var timeline: WallCheckRun.Timeline?
        var check: WallCheck?
        var advice: WallCheckAdvice?
        /// The sensor cannot work at all.
        var problem: Phrase?
        var isMicrophoneDenied = false
    }
    @Published private(set) var face = Face()
    @Published var travel = 15.0 { didSet { run.travel = travel } }
    @Published var place = ""
    let isDemo: Bool
    let store: WallCheckStore

    private let engine: ContactEngine
    private var run: WallCheckRun
    private var bag: AnyCancellable?
    private var wasRunning: Bool?
    private var result: WallCheck?
    /// Tries without success that were not saved.
    private var failedNow = 0

    init(engine: ContactEngine, store: WallCheckStore) {
        self.engine = engine; self.store = store; isDemo = engine.isDemo
        run = WallCheckRun(isDemo: engine.isDemo)
        place = engine.place?.isEmpty == false ? engine.place ?? "" : engine.check?.place ?? ""
    }

    func appear() {
        if engine.checks == nil { engine.checks = store }
        if wasRunning == nil { wasRunning = engine.isWanted }
        if bag == nil { bag = engine.ticks.sink { [weak self] t in MainActor.assumeIsolated { self?.received(t.snapshot, t.numbers, t.now) } } }
        engine.start()
        if isDemo { play() }
    }

    func disappear() {
        guard let before = wasRunning else { return }
        wasRunning = nil; bag = nil
        if before { engine.play(.story) } else { engine.stop() }
    }

    func restart() {
        if result?.isPassed == false { failedNow += 1 }
        run = WallCheckRun(travel: travel, isDemo: isDemo)
        result = nil
        play(); show()
    }

    func change(_ body: (inout WallCheckRun) -> Void) { body(&run); play(); show() }

    func save() {
        guard !isDemo, var c = result else { return }
        let name = place.trimmingCharacters(in: .whitespacesAndNewlines)
        c.place = name.isEmpty ? L("Duvar", "Wall") : name
        store.add(c)
        engine.place = c.place
    }

    private func received(_ s: ContactSnapshot, _ n: ContactNumbers, _ now: Double) {
        let before = run.step
        run.update(s, n, at: now)
        if run.step != before { play() }
        show()
    }

    /// The people behind the demo wall do what is asked for.
    private func play() {
        guard isDemo else { return }
        engine.play(run.step == .knocks ? .knocks : run.step == .walk ? .walk : .silence)
    }

    private func show() {
        var f = Face(step: run.step, interruption: run.interruption, readiness: run.readiness, progress: (run.progress * 20).rounded() / 20,
                     isLearningAgain: run.isLearningAgain, isWaitingLong: run.isWaitingLong, tapsFelt: run.tapsFelt, tapsHeard: run.tapsHeard,
                     secondsLeft: run.secondsLeft, timeline: run.timeline, isMicrophoneDenied: engine.isMicrophoneDenied)
        (f.walkedFelt, f.walkedHeard) = run.walked
        if case .unavailable(let why) = engine.state { f.problem = why }
        if run.step == .result {
            if result == nil { result = run.check(place: "") }
            f.check = result
            f.advice = result.flatMap {
                WallCheckAdvice($0, isMicrophoneOn: run.readiness.hasMicrophone == true, isLyingFlat: run.readiness.isLyingFlat,
                                failedBefore: failedNow + store.checks.filter { !$0.isPassed }.count)
            }
        }
        if f != face { face = f }
    }
}

// MARK: Pages

private struct Page: View {
    static let count = 5
    @ObservedObject var model: WallCheckModel
    let face: WallCheckModel.Face

    /// Changes when another page is shown.
    var key: String { face.interruption != nil ? "interrupted" : face.problem != nil && face.step == .place ? "problem" : number == 3 ? "timed" : "\(face.step)" }
    /// Which of the five parts this belongs to.
    var number: Int {
        switch face.step { case .place: 0; case .learning, .knocks: 1; case .briefing: 2; case .travel, .walk, .still: 3; case .result: 4 }
    }

    var body: some View {
        if let why = face.interruption { interrupted(why) } else {
            switch face.step {
            case .place: place
            case .learning: learning
            case .knocks: knocks
            case .briefing: briefing
            case .travel, .walk, .still: timed
            case .result: if let c = face.check { ResultPage(model: model, face: face, check: c) }
            }
        }
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.title.weight(.semibold)).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
    private func note(_ text: String, _ color: Color = Theme.dim) -> some View {
        Text(text).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: 1

    @ViewBuilder private var place: some View {
        title(L("Telefonu duvara yasla", "Lean the phone on the wall"))
        LeaningPhone().frame(height: 150).frame(maxWidth: .infinity).accessibilityHidden(true)
        PlacingSteps()
        if let problem = face.problem {
            VStack(alignment: .leading, spacing: 4) { note(problem.text, Theme.warn); if MotionHub.shared.needsPermission { SettingsLink() } }.panel()
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Tick(isOn: face.readiness.isStill, text: L("Telefon kıpırdamıyor", "The phone is still"))
                Tick(isOn: face.readiness.hasVibration, text: L("Titreşim ölçülüyor", "Vibration is measured"))
                Tick(isOn: face.readiness.hasMicrophone, text: face.readiness.hasMicrophone == false ? L("Mikrofon kapalı, yalnız titreşimle sürer", "No microphone, goes on with vibration only")
                     : L("Mikrofon dinliyor", "The microphone listens"))
                if face.isMicrophoneDenied { SettingsLink() }
                if face.readiness.isLyingFlat {
                    note(L("Telefon yatık duruyor. Arkasını duvara yasla.", "The phone lies flat. Lean its back on the wall."), Theme.warn).font(.subheadline)
                }
            }
            .panel()
            note(L("Hepsi tamam olunca kendiliğinden devam eder.", "It goes on by itself once everything is ready.")).font(.footnote)
        }
    }

    // MARK: 2

    @ViewBuilder private var learning: some View {
        title(L("Kıpırdama", "Keep still"))
        note(face.isLearningAgain ? L("Sessizliği yeniden öğreniyor. Telefona dokunma.", "It learns again what quiet is. Do not touch the phone.")
             : L("Telefon bu duvarın sessiz hâlini öğreniyor. Birkaç saniye sürer.", "The phone learns what this wall is like when it is quiet. It takes a few seconds."))
        ProgressView(value: face.progress).tint(Theme.calm).accessibilityLabel(L("Sessizliği öğreniyor", "Learning what quiet is"))
    }

    @ViewBuilder private var knocks: some View {
        title(L("Duvara 3 kez vur", "Knock on the wall 3 times"))
        note(L("Telefondan bir iki metre uzağa, yumruğunla, birer saniye arayla.", "One or two metres from the phone, with your fist, about a second apart."))
        VStack(alignment: .leading, spacing: 16) {
            KnockRow(title: L("Hissedilen", "Felt"), count: face.tapsFelt)
            KnockRow(title: L("Duyulan", "Heard"), count: face.tapsHeard)
        }
        .panel()
        note(L("Vuruşlar telefona ulaşmıyor olabilir. Biraz daha sert vur ya da böyle devam et. Bu da bir sonuç.",
               "The knocks may not reach the phone. Knock a little harder, or go on like this. That is a result too."))
            .opacity(face.isWaitingLong ? 1 : 0).accessibilityHidden(!face.isWaitingLong)
    }

    // MARK: 3

    @ViewBuilder private var briefing: some View {
        title(L("Şimdi öbür tarafa geç", "Now go to the other side"))
        note(L("Önce oku. Süre, düğmeye basınca başlar.", "Read this first. The time starts when you press the button."))
        NumberedLines([
            L("Duvarın öbür tarafındaki odaya git.", "Go to the room on the other side of the wall."),
            L("Sayaç bitince 20 saniye normal yürü.", "When the countdown ends, walk normally for 20 seconds."),
            L("Sonra 20 saniye kıpırdamadan dur.", "Then stand still for 20 seconds."),
            L("Dön, sonuç ekranda.", "Come back; the result is on the screen."),
        ])
        .panel()
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Gitmek için süre", "Time to get there")).font(.subheadline).foregroundStyle(Theme.dim)
            Picker(L("Gitmek için süre", "Time to get there"), selection: $model.travel) {
                ForEach([15.0, 30, 45], id: \.self) { Text(Words.duration($0)).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        note(L("Telefon ses çıkarmaz, çünkü bu ölçümü bozar. Saniyeleri içinden say.", "The phone makes no sound, because that would disturb the measurement. Count the seconds in your head.")).font(.footnote)
    }

    // MARK: 4

    @ViewBuilder private var timed: some View {
        let isWaiting = face.step == .travel && face.secondsLeft == 0
        VStack(spacing: 20) {
            title(face.step == .travel ? L("Yan odaya geç", "Go next door") : face.step == .walk ? L("Yürü", "Walk") : L("Dur, kıpırdama", "Stop, keep still"))
            Countdown(seconds: face.secondsLeft ?? 0, total: face.step == .travel ? model.travel : WallCheckRun.walkSeconds,
                      color: face.step == .walk ? Theme.motion : Theme.calm)
            Text(isWaiting ? L("Telefon hazırlanıyor. Birazdan başlar.", "The phone is getting ready. It starts in a moment.")
                 : face.step == .travel ? L("Telefona dokunma.", "Do not touch the phone.")
                 : L("Hissedilen: \(face.walkedFelt) · Duyulan: \(face.walkedHeard)", "Felt: \(face.walkedFelt) · Heard: \(face.walkedHeard)"))
                .monospacedDigit().foregroundStyle(Theme.dim).multilineTextAlignment(.center).frame(maxWidth: .infinity)
            CourseStrip(line: face.timeline).opacity(face.timeline == nil ? 0 : 1)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func interrupted(_ why: WallCheckRun.Interruption) -> some View {
        title(why == .moved ? L("Telefon oynadı", "The phone moved") : L("Ölçüm koptu", "The measurement broke off"))
        note(why == .left ? L("Yürüyüş bitmeden uygulama ekrandan ayrıldı, bu yüzden sayılmadı. Uygulama açık kalsın ve yalnız yürüyüşü tekrarla.",
                              "The app left the screen before the walk was over, so the walk does not count. Leave the app open and repeat only the walk.")
             : why == .moved ? L("Yürüyüş sırasında telefon yerinden oynadı ya da kaydı, bu yüzden sayılmadı. Sağlam yasla ve yalnız yürüyüşü tekrarla.",
                               "The phone moved or slipped during the walk, so the walk does not count. Lean it firmly and repeat only the walk.")
             : L("Yürüyüş sırasında sensörden veri gelmedi, bu yüzden sayılmadı. Uygulama açık kalsın ve yalnız yürüyüşü tekrarla.",
                 "No data came from the sensor during the walk, so the walk does not count. Leave the app open and repeat only the walk."), Theme.text)
    }
}

// MARK: Result

extension WallCheck.Verdict {
    /// Nothing felt is a result, not a fault, so it is never red.
    var color: Color { switch self { case .good: Theme.calm; case .weak, .soundOnly: Theme.motion; case .deaf: Theme.text } }
}

private struct ResultPage: View {
    @ObservedObject var model: WallCheckModel
    let face: WallCheckModel.Face
    let check: WallCheck

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(check.verdict.title).font(.largeTitle.weight(.semibold)).foregroundStyle(check.verdict.color)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            Text(check.verdict.meaning).fixedSize(horizontal: false, vertical: true)
        }
        if let a = face.advice {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Sıradaki deneme", "What to try next")).font(.caption).foregroundStyle(Theme.dim)
                Text(a.title).font(.headline)
                Text(a.text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .panel()
        } else {
            Text(L("Telefonu hep bu noktaya koy. Yeri değişirse yeniden test et.", "Always put the phone at this spot. Test again when it moves."))
                .font(.subheadline).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 10) {
            row("", L("Hissedilen", "Felt"), L("Duyulan", "Heard")).font(.caption).foregroundStyle(Theme.dim).accessibilityHidden(true)
            counts(L("3 vuruş", "3 knocks"), check.tapsFelt, check.tapsHeard)
            counts(L("Yürürken", "Walking"), check.stepsFelt, check.stepsHeard)
            counts(L("Dururken", "Standing still"), check.falseFelt, check.falseHeard)
            CourseStrip(line: face.timeline)
        }
        .panel()
        if model.isDemo {
            Text(L("Bu bir demo sonucu. Kaydedilmez.", "This is a demo result. It is not saved.")).font(.footnote).foregroundStyle(Theme.dim)
        } else { name }
    }

    private func row(_ a: String, _ b: String, _ c: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(a).frame(maxWidth: .infinity, alignment: .leading)
            Text(b).frame(minWidth: 70, alignment: .trailing)
            Text(c).frame(minWidth: 70, alignment: .trailing)
        }
    }
    private func counts(_ title: String, _ felt: Int, _ heard: Int) -> some View {
        row(title, "\(felt)", "\(heard)").monospacedDigit()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(L("\(felt) hissedildi, \(heard) duyuldu", "\(felt) felt, \(heard) heard"))
    }

    /// Names used before, then a few usual ones.
    private var suggestions: [String] {
        let usual = [L("Yatak odası", "Bedroom"), L("Salon", "Living room"), L("Mutfak", "Kitchen"), L("Koridor", "Hallway")]
        return Array((model.store.places + usual.filter { !model.store.places.contains($0) }).prefix(6))
    }

    private var name: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Bu yerin adı", "Name of this spot")).font(.headline)
            TextField(L("Yatak odası duvarı", "Bedroom wall"), text: $model.place)
                .textFieldStyle(.plain).submitLabel(.done).padding(12)
                .background(Theme.ink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.line))
                .accessibilityLabel(L("Bu yerin adı", "Name of this spot"))
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(suggestions, id: \.self) { s in
                        Button { model.place = s } label: {
                            Text(s).font(.subheadline).padding(.horizontal, 14).frame(minHeight: 44)
                                .foregroundStyle(model.place == s ? Theme.ink : Theme.text)
                                .background(model.place == s ? Theme.calm : Theme.line, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(model.place == s ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .panel()
    }
}

// MARK: Parts

private struct Tick: View {
    /// nil = not known yet.
    let isOn: Bool?
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: isOn == true ? "checkmark.circle.fill" : "circle").foregroundStyle(isOn == true ? Theme.calm : Theme.dim)
                .contentTransition(.opacity).animation(.easeInOut(duration: 0.2), value: isOn)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityValue(isOn == true ? L("tamam", "ready") : L("bekleniyor", "waiting"))
    }
}

private struct KnockRow: View {
    let title: String
    let count: Int
    @ScaledMetric(relativeTo: .title) private var size: CGFloat = 26
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        // Beside the circles a large word would break in the middle.
        (type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 14))) {
            Text(title).font(.headline)
            if !type.isAccessibilitySize { Spacer(minLength: 0) }
            HStack(spacing: 14) {
                ForEach(0..<WallCheckRun.knocksAsked, id: \.self) { i in
                    Circle().strokeBorder(i < count ? Theme.motion : Theme.line, lineWidth: 2)
                        .background(Circle().fill(i < count ? Theme.motion : .clear)).frame(width: size, height: size)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: count)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(count) / \(WallCheckRun.knocksAsked)")
    }
}

/// Readable from the door.
private struct Countdown: View {
    let seconds: Int
    let total: Double
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var isStill

    var body: some View {
        ZStack {
            Circle().stroke(Theme.line, lineWidth: 10)
            Circle().trim(from: 0, to: total > 0 ? min(1, Double(seconds) / total) : 0)
                .stroke(color, style: StrokeStyle(lineWidth: 10, lineCap: .round)).rotationEffect(.degrees(-90))
                .animation(isStill ? nil : .linear(duration: 1), value: seconds)
            Text("\(seconds)").font(Theme.reading(120)).foregroundStyle(color).minimumScaleFactor(0.5).lineLimit(1).padding(30)
        }
        .frame(maxWidth: 260).aspectRatio(1, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Kalan süre", "Time left"))
        .accessibilityValue(Words.duration(Double(seconds)))
    }
}

/// The walk and the standing still, second by second. Felt above the line, heard below it.
private struct CourseStrip: View {
    let line: WallCheckRun.Timeline?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Canvas { context, size in
                guard let line, line.length > 0 else { return }
                let scale = size.width / CGFloat(line.length), middle = size.height / 2
                func zone(_ from: Double, _ to: Double, _ color: Color) {
                    context.fill(Path(CGRect(x: from * scale, y: 0, width: (to - from) * scale, height: size.height)), with: .color(color))
                }
                zone(0, line.walkEnd, Theme.motion.opacity(0.12))
                zone(line.stillStart, line.length, Theme.calm.opacity(0.12))
                var axis = Path()
                axis.move(to: CGPoint(x: 0, y: middle)); axis.addLine(to: CGPoint(x: size.width, y: middle))
                context.stroke(axis, with: .color(Theme.line), lineWidth: 1)
                for b in line.beats {
                    let x = b.time * scale, h = middle - 4
                    if b.isFelt { context.fill(Path(CGRect(x: x - 1, y: middle - (b.isFaint ? h * 0.6 : h), width: 2, height: b.isFaint ? h * 0.6 : h)), with: .color(Theme.motion)) }
                    if b.isHeard { context.fill(Path(CGRect(x: x - 1, y: middle, width: 2, height: h)), with: .color(Theme.calm)) }
                }
            }
            .frame(height: 64).clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Text(L("Yürürken", "Walking")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L("Dururken", "Standing still")).frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(L("Üstte hissedilen, altta duyulan.", "Felt above, heard below."))
        }
        .font(.caption).foregroundStyle(Theme.dim)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Testin akışı", "Course of the check"))
        .accessibilityValue(line.map { l in
            let felt = l.beats.filter(\.isFelt).count, heard = l.beats.filter(\.isHeard).count
            return L("\(felt) hissedildi, \(heard) duyuldu", "\(felt) felt, \(heard) heard")
        } ?? "")
    }
}

/// The phone on the floor, its back against the wall, seen from the side.
private struct LeaningPhone: View {
    var body: some View {
        Canvas { context, size in
            let floor = size.height - 12, wall = size.width / 2 + 40
            var room = Path()
            room.move(to: CGPoint(x: size.width / 2 - 110, y: floor)); room.addLine(to: CGPoint(x: wall, y: floor)); room.addLine(to: CGPoint(x: wall, y: 0))
            context.stroke(room, with: .color(Theme.dim), lineWidth: 3)
            context.fill(Path(CGRect(x: wall + 1.5, y: 0, width: 16, height: floor + 1.5)), with: .color(Theme.line))
            // Its top edge touches the wall, its foot stands a little away from it.
            let length = floor - 26, foot = CGPoint(x: wall - 34, y: floor - 2)
            let top = CGPoint(x: wall - 5, y: floor - 2 - (length * length - 29 * 29).squareRoot())
            var phone = Path()
            phone.move(to: foot); phone.addLine(to: top)
            context.stroke(phone, with: .color(Theme.calm), style: StrokeStyle(lineWidth: 9, lineCap: .round))
            // Steps from the other side.
            for i in 0..<3 {
                let r = 14 + CGFloat(i) * 13
                var arc = Path()
                arc.addArc(center: CGPoint(x: wall + 74, y: floor * 0.5), radius: r, startAngle: .degrees(145), endAngle: .degrees(215), clockwise: false)
                context.stroke(arc, with: .color(Theme.motion.opacity(1 - 0.28 * Double(i))), style: StrokeStyle(lineWidth: 3, lineCap: .round))
            }
        }
    }
}
#endif
