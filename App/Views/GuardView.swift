import SwiftUI
import RadarKit

struct GuardSetupView: View {
    @EnvironmentObject private var guardian: GuardController
    @EnvironmentObject private var language: LanguageStore
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Page(Route.guardMode.title) {
            InterruptedNote()
            if type.isAccessibilitySize { startArea }
            VStack(alignment: .leading, spacing: 8) {
                step(1, L("Telefonu şarja tak, duvara daya.", "Plug the phone in and lean it on the wall."))
                step(2, L("Başlat’a bas ve evden çık. Geri sayım, sensörler çalışınca başlar.",
                          "Press Start and leave. The countdown begins once the sensors work."))
                step(3, L("Hareket olursa ya da telefon yerinden oynarsa bu telefon uyarır, günlüğe yazar.",
                          "On movement, or when the phone is moved, this phone alerts and writes it to the log."))
            }.panel()

            if !guardian.isDemoRun { notes }
            options
            VStack(alignment: .leading, spacing: 10) {
                limit(L("Uygulama kapatılırsa ya da pil biterse durur.", "Stops when the app is closed or the battery is empty."))
                limit(L("Telefon kilitliyken yalnız duvarı dinler, radyo durur.", "While the phone is locked it listens to the wall only. Radio stops."))
                limit(L("Sertifikalı bir alarm değildir. Güvenliğini buna bırakma.", "Not a certified alarm. Do not rely on it for your safety."))
            }.panel()
        }
        // Always in sight, with the reason when it cannot start. Large letters would leave no room for the page, so there it comes first.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !type.isAccessibilitySize {
                startArea.padding(.horizontal, Theme.gutter).padding(.vertical, 12).background(Theme.ink)
                    .overlay(alignment: .top) { Theme.line.frame(height: 1) }
            }
        }
        .task {
            // The volume is not reported reliably while no sound plays, and the user may come back from Settings.
            while !Task.isCancelled {
                await guardian.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onDisappear { guardian.cancelPreparation(); guardian.stopTryingSiren() }
    }

    // MARK: Options

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack { Text(delayTitle); Spacer(); picker }
                VStack(alignment: .leading, spacing: 4) { Text(delayTitle); picker }
            }
            Divider().overlay(Theme.line)
            Toggle(isOn: guardian.$loud) {
                option(L("Yüksek sesle uyar", "Alert loudly"),
                       L("Hareket olunca \(Siren.length) saniye siren çalar. O sırada duvarı dinleyemez.",
                         "Sounds a siren for \(Siren.length) seconds on movement. It cannot listen to the wall meanwhile."))
            }
            if guardian.loud, !guardian.isDemoRun {
                Button(guardian.isTryingSiren ? L("Sesi kes", "Stop the sound") : L("Sireni dene (yüksek ses)", "Try the siren (loud)")) {
                    if guardian.isTryingSiren { guardian.stopTryingSiren() } else { guardian.trySiren() }
                }
                .buttonStyle(.text)
            }
            Divider().overlay(Theme.line)
            Toggle(isOn: guardian.$hints) { option(L("Zayıf işarette de uyar", "Alert on weak signs too"), L("Yanlış uyarı artar.", "Causes more false alerts.")) }
            Divider().overlay(Theme.line)
            Toggle(isOn: guardian.$pets) {
                option(L("Evcil hayvan seslenince haber ver", "Tell me when a pet keeps calling"),
                       L("Bir dakikada 3 havlama ya da miyavlama duyulursa, en çok 10 dakikada bir. Kimin hayvanı olduğunu bilemez, siren çalmaz.",
                         "After 3 barks or meows in a minute, at most every 10 minutes. It cannot tell whose pet it is, and sounds no siren."))
            }
        }
        .disabled(guardian.preparation != nil)
        .panel()
    }

    private var delayTitle: String { L("Çıkış süresi", "Time to leave") }
    @ViewBuilder private var picker: some View {
        if guardian.isDemoRun { Text(Words.duration(GuardController.demoExitDelay)).foregroundStyle(Theme.dim) } else { delays }
    }
    private var delays: some View {
        Picker(delayTitle, selection: guardian.$exitDelay) {
            ForEach([30, 60, 120, 300], id: \.self) { Text(Words.duration(TimeInterval($0))).tag($0) }
        }.pickerStyle(.menu).labelsHidden()
    }
    private func option(_ s: String, _ sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(s)
            Text(sub).font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Checks

    private var notes: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(guardian.readiness.notes.filter { $0.weight != .blocks }) { note in
                VStack(alignment: .leading, spacing: 4) {
                    Label(note.text.text, systemImage: note.icon).foregroundStyle(note.colour).fixedSize(horizontal: false, vertical: true)
                    if note.opensSettings { SettingsButton().buttonStyle(.text) }
                }
            }
        }.font(.subheadline)
    }

    // MARK: Start

    @ViewBuilder private var startArea: some View {
        if let step = guardian.preparation {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    ProgressView()
                    Text(step == .permissions ? L("İzinler soruluyor. Daha çıkma.", "Asking for permissions. Do not leave yet.")
                         : L("Sensörler deneniyor. Daha çıkma.", "Trying the sensors. Do not leave yet."))
                        .fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
                Button(L("Vazgeç", "Cancel")) { guardian.cancelPreparation() }.buttonStyle(Wide(filled: false))
            }
        } else {
            let ready = guardian.isDemoRun ? GuardReadiness() : guardian.readiness
            VStack(alignment: .leading, spacing: 12) {
                if let why = ready.wallProblem ?? guardian.failure {
                    Label(L("Duvar dinlenemiyor. ", "Cannot listen to the wall. ") + why.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    if ready.wallNeedsPermission { SettingsButton().buttonStyle(.text) }
                }
                Label(L("Uyarı yalnız bu iPhone’da çıkar, başka telefona gitmez.", "Alerts stay on this iPhone. No other phone is told."), systemImage: "iphone")
                    .font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
                if ready.wallProblem == nil || !ready.canStartWithoutWall {
                    Button(guardian.failure == nil ? L("Başlat", "Start") : L("Yeniden dene", "Try again")) { guardian.start() }
                        .buttonStyle(Wide()).disabled(ready.isBlocked)
                }
                if ready.canStartWithoutWall, ready.wallProblem != nil || guardian.failure != nil {
                    Button(L("Yalnız radyoyla başlat", "Start with radio only")) { guardian.start(withoutWall: true) }.buttonStyle(Wide(filled: false))
                }
            }
        }
    }

    private func step(_ n: Int, _ s: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(n)").font(.system(.headline, design: .rounded)).foregroundStyle(Theme.calm)
            Text(s).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
    private func limit(_ s: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "xmark").font(.footnote.weight(.bold)).foregroundStyle(Theme.warn).accessibilityHidden(true)
            Text(s).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension GuardReadiness.Note {
    var icon: String { switch weight { case .blocks: "exclamationmark.triangle.fill"; case .warns: "exclamationmark.triangle"; case .tells: "info.circle" } }
    var colour: Color { switch weight { case .blocks: Theme.warn; case .warns: Theme.motion; case .tells: Theme.dim } }
}

/// Dark screen while guarding. A tap brings the controls back for a few seconds. Knows only GuardController, and while it rests
/// it has nothing to redraw but one line a minute.
struct GuardRunningView: View {
    @EnvironmentObject private var guardian: GuardController
    @EnvironmentObject private var language: LanguageStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var wasTouched = true
    /// Counts the touches, so that each one starts the time again.
    @State private var touches = 0

    private var isAlarm: Bool { if case .alarm = guardian.phase { true } else { false } }
    private var isPreparing: Bool { switch guardian.phase { case .leaving, .settling: true; default: false } }
    private var isLeaving: Bool { if case .leaving = guardian.phase { true } else { false } }
    private var isAwake: Bool { isAlarm || isLeaving || wasTouched || guardian.isDemoRun }

    var body: some View {
        ZStack {
            (isAlarm ? Theme.motion : Color.black).ignoresSafeArea()
            if isAwake {
                ScrollView { full.padding(Theme.gutter).padding(.top, 24) }.scrollBounceBehavior(.basedOnSize).transition(.opacity)
            } else { resting.transition(.opacity) }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isAwake)
        .contentShape(Rectangle())
        .onTapGesture(perform: wake)
        .task(id: touches) {
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { wasTouched = false }
        }
        .onChange(of: isAwake, initial: true) { _, on in if on { guardian.restoreBrightness() } else { guardian.dim() } }
        // Unlocked: somebody wants to see it.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in wake() }
        .statusBarHidden(!guardian.isDemoRun)
        .persistentSystemOverlays(.hidden)
        .onDisappear { guardian.restoreBrightness() }
    }

    private func wake() { wasTouched = true; touches += 1 }

    /// Nearly black. The text walks a little every minute so an OLED screen does not keep a trace.
    private var resting: some View {
        TimelineView(.periodic(from: .now, by: 60)) { ctx in
            let minute = Int(ctx.date.timeIntervalSinceReferenceDate / 60)
            VStack(spacing: 6) {
                Text(headline).font(Theme.reading(30))
                Text(L("Ekrana dokun", "Tap the screen")).font(.footnote)
            }
            .foregroundStyle(guardian.isBlind ? Theme.warn : Theme.dim)
            .offset(x: CGFloat(minute % 5 - 2) * 14, y: CGFloat(minute % 7 - 3) * 22)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, wake)
    }

    private var headline: String {
        switch guardian.phase {
        case .off, .leaving: ""
        case .settling where guardian.blindness == nil: L("Sessizlik bekleniyor", "Waiting for quiet")
        case .settling, .armed:
            switch guardian.blindness {
            case .noReading: L("Ölçüm yok", "No reading")
            case .cannotAlert: L("Uyarı veremez", "Cannot alert")
            case nil: guardian.isListening ? L("Dinliyor", "Listening") : L("Ölçüm bekleniyor", "Waiting for a reading")
            }
        case .alarm:
            guardian.lastAlert?.phoneMoved == true ? L("Telefon oynadı", "Phone moved")
                : guardian.lastAlert?.certain == false ? L("Hareket olabilir", "Maybe movement") : L("Hareket var", "Movement")
        }
    }

    private var line: String {
        switch guardian.phase {
        case .off: return ""
        case .leaving: return L("Şimdi çık. Telefona dokunma.", "Leave now. Do not touch the phone.")
        case .settling where guardian.blindness == nil: return L("Ev sakinleşince dinlemeye başlar.", "Starts listening when the home is quiet.")
        case .settling, .armed:
            switch guardian.blindness {
            case .noReading: return guardian.explanation
            case .cannotAlert: return guardian.shortfall.text
            case nil: return guardian.isListening ? L("Şu an: \(guardian.status.title).", "Now: \(guardian.status.title).") : guardian.explanation
            }
        case .alarm:
            let a = guardian.lastAlert, time = a.map { $0.time.clock } ?? ""
            return a?.phoneMoved == true ? L("\(time) · Evi dinleyen telefon kıpırdadı.", "\(time) · The guarding phone was moved.")
                : "\(time) · " + (a?.place ?? L("Yer bilinmiyor", "Place not known"))
        }
    }

    private var full: some View {
        VStack(alignment: .leading, spacing: 18) {
            if case .leaving(let until) = guardian.phase, guardian.blindness != nil {
                // Nothing would listen. Say so while somebody is still here to put it right.
                trouble(headline: guardian.blindness == .noReading ? L("Ölçüm yok", "No reading") : L("Uyarı veremez", "Cannot alert"),
                        line: guardian.blindness == .noReading ? guardian.explanation : guardian.shortfall.text)
                Countdown(until: until, size: 24)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if case .leaving(let until) = guardian.phase { Countdown(until: until, size: 48) }
                    else { Text(headline).font(Theme.reading(48)).lineLimit(2).minimumScaleFactor(0.5) }
                    Text(line).font(.title3).fixedSize(horizontal: false, vertical: true)
                    if isAlarm, let why = guardian.lastAlert?.evidence, !why.isEmpty { Text(why.text).fixedSize(horizontal: false, vertical: true) }
                }
                .foregroundStyle(guardian.isBlind && !isAlarm ? Theme.warn : isAlarm ? Theme.ink : Theme.text)
                .accessibilityElement(children: .combine)
                if isPreparing, guardian.blindness == nil, guardian.status == .noReading {
                    Text(guardian.explanation).foregroundStyle(guardian.isLearning ? Theme.dim : Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
                if guardian.isBlind, !isAlarm, guardian.missesPermission { SettingsButton().buttonStyle(.text) }
            }
            if guardian.alertCount > 0, !isAlarm, let a = guardian.lastAlert {
                Text(L("\(guardian.alertCount) uyarı. Son: \(a.time.clock)", "\(Words.count(guardian.alertCount, "alert")). Last: \(a.time.clock)")).foregroundStyle(Theme.motion)
            }
            if let call = guardian.lastPetCall {
                Text(call.subject == .cat ? L("Kedi sesi, \(call.time.clock)", "Cat sound, \(call.time.clock)")
                     : L("Köpek sesi, \(call.time.clock)", "Dog sound, \(call.time.clock)"))
            }
            if let gap = guardian.gaps.first {
                let total = Words.duration(guardian.gaps.reduce(0) { $0 + $1.length })
                note(L("Toplam \(total) ölçüm yoktu. Son kesinti: \(gap.start.date.clock)–\(gap.end.date.clock).",
                       "No reading for \(total) in all. Last gap: \(gap.start.date.clock)–\(gap.end.date.clock)."))
            }
            if let problem = guardian.logProblem { note(problem.text) }
            if !guardian.onCharger, !guardian.isDemoRun { note(L("Şarjda değil. Pil bitince dinleme durur.", "Not charging. Guarding stops when the battery is empty.")) }
            if isAlarm {
                Button(guardian.isSounding ? L("Sesi kes, dinlemeye devam et", "Stop the sound, keep listening")
                       : L("Gördüm, dinlemeye devam et", "Seen, keep listening")) { guardian.acknowledge() }
                    .buttonStyle(Wide(colour: Theme.ink, label: Theme.text))
            }
            Button(L("Dinlemeyi bitir", "Stop guarding")) { guardian.finish() }
                .buttonStyle(Wide(filled: false, colour: isAlarm ? Theme.ink : Theme.calm, outline: isAlarm ? Theme.ink : Theme.line))
            if !isAlarm, !(isLeaving && guardian.isBlind) {
                Text(footer).font(.footnote).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(isAlarm ? Theme.ink : Theme.text)
    }

    private var footer: String {
        guardian.canLock || guardian.isDemoRun
            ? L("Telefonu kilitleyebilirsin, uygulamayı kapatma. Kilitliyken yalnız duvarı dinler. Uyarı yalnız bu telefonda çıkar.",
                "You can lock the phone, but do not close the app. While locked it listens to the wall only. Alerts appear on this phone only.")
            : L("Mikrofon kapalı: telefonu kilitleme, uygulamadan çıkma. Uyarı yalnız bu telefonda çıkar.",
                "The microphone is off: do not lock the phone or leave the app. Alerts appear on this phone only.")
    }

    private func note(_ s: String) -> some View {
        Text(s).foregroundStyle(isAlarm ? Theme.ink : Theme.warn).fixedSize(horizontal: false, vertical: true)
    }
    private func trouble(headline: String, line: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(headline).font(Theme.reading(48)).lineLimit(2).minimumScaleFactor(0.5)
                Text(line).font(.title3).fixedSize(horizontal: false, vertical: true)
                Text(L("Daha çıkma.", "Do not leave yet.")).font(.title3.weight(.semibold))
            }.foregroundStyle(Theme.warn).accessibilityElement(children: .combine)
            if guardian.missesPermission { SettingsButton().buttonStyle(.text) }
        }
    }
}

/// The only thing on the guard screen that has to be drawn every second.
private struct Countdown: View {
    /// `Uptime`
    let until: TimeInterval
    let size: CGFloat
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Text(Words.seconds(until - Uptime.now)).font(Theme.reading(size))
        }
    }
}

private extension Words {
    static func seconds(_ t: TimeInterval) -> String { let n = max(0, Int(t.rounded(.up))); return L("\(n) sn", "\(n) s") }
}
