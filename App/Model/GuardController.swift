import AVFoundation
import Combine
import SwiftUI
import UserNotifications
import RadarKit

/// Guard mode: gets everything ready, runs GuardMachine and turns its actions into screen, notification and sound.
///
/// It goes on when the phone is locked or the app leaves the screen, as long as the microphone is open: then iOS lets the app run
/// (audio background mode). Whether motion samples keep coming on a locked phone is not taken for granted: every stretch
/// without them is reported, written to the log and kept in `gaps`.
///
/// Durations use `Uptime.now`; `at now:` parameters are calendar time, for the log.
@MainActor final class GuardController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    enum Preparation: Equatable { case permissions, sensors }
    struct Alert: Equatable {
        var time: Date; var place: String?; var certain: Bool; var phoneMoved = false
        /// What had shown it, at the moment of the alert.
        var evidence = Phrase.empty
    }
    struct PetCall: Equatable { var time: Date; var subject: RadarKit.Subject }

    @Published private(set) var phase: GuardMachine.Phase = .off
    /// Between "Başlat" and the countdown: permissions are asked and the sensors have to prove that they work.
    @Published private(set) var preparation: Preparation?
    /// Why the countdown did not start.
    @Published private(set) var failure: Phrase?
    /// Everything the setup screen has to say. Kept up to date by `refresh()`.
    @Published private(set) var readiness = GuardReadiness()

    /// Armed, and an alert is possible at this moment. Only then may the screen say "Dinliyor".
    @Published private(set) var isListening = false
    /// Why no alert is possible, once that has lasted a while.
    @Published private(set) var blindness: GuardMachine.Blindness?
    var isBlind: Bool { blindness != nil }
    /// What is still measuring, for when that is not enough for an alert.
    @Published private(set) var shortfall = Phrase.empty
    @Published private(set) var status: HomeStatus = .noReading
    @Published private(set) var explanation = ""
    /// Some sensor is still learning the quiet level; no reading yet, but nothing is wrong.
    @Published private(set) var isLearning = false
    /// The phone may be locked: the microphone is open, so iOS will let the app go on.
    @Published private(set) var canLock = false
    /// Stretches of this run in which no alert was possible, newest first.
    @Published private(set) var gaps: [GapFinder.Gap] = []

    /// What the last alert said, kept until guard mode ends.
    @Published private(set) var lastAlert: Alert?
    @Published private(set) var alertCount = 0
    @Published private(set) var lastPetCall: PetCall?
    @Published private(set) var onCharger = true
    @Published private(set) var logProblem: Phrase?
    /// Guard mode ended without the user ending it. Shown until seen or until the next start, also after a relaunch.
    @Published private(set) var interruption: GuardInterruption?
    @Published private(set) var isSounding = false
    @Published private(set) var isTryingSiren = false

    @AppStorage("guardExitDelay") var exitDelay = 60
    @AppStorage("guardLoud") var loud = false
    @AppStorage("guardHints") var hints = false
    @AppStorage("guardPets") var pets = false

    /// Nobody leaves the home for a demo.
    static let demoExitDelay: TimeInterval = 5

    var isOn: Bool { phase != .off }
    var isDemoRun: Bool { isDemo() }
    /// Something that can be put right in Settings.
    var missesPermission: Bool { senses.map { $0.wallNeedsPermission || $0.isMicrophoneDenied || $0.hasRadioDevices && $0.isBluetoothDenied } ?? false }
    /// After the exit delay; events from now on are marked in the log.
    var isWatching: Bool { switch phase { case .armed, .alarm: true; default: false } }

    private var machine = GuardMachine()
    private var finder = GapFinder()
    private var calls = PetCalls()
    private var senses: (any GuardSenses)?
    private let outlet: any GuardOutlet
    private let journal: GuardJournal
    /// Seconds the sensors get to prove themselves, not counting the time in which iOS asks something.
    private let patience: TimeInterval
    private var isDemo: () -> Bool = { false }
    private var changed: () -> Void = {}
    private var record: (HomeEvent) -> Void = { _ in }
    private var checkCanSave: () async -> Phrase? = { nil }
    private var currentLogProblem: () -> Phrase? = { nil }
    private var isWallTested: () -> Bool? = { nil }
    private var finished: ((Bool) -> Void)?
    private var bag: Set<AnyCancellable> = []
    private var preparing: Task<Void, Never>?

    // Uptimes
    private var deafUntil: TimeInterval = 0
    private var excusedUntil: TimeInterval = 0
    private var lastRevival: TimeInterval = 0
    private var lastSign: TimeInterval = -.infinity
    private var soundTurn = 0, sirenTurn = 0
    private var brightness: CGFloat?
    private var frozen = false
    private var isAway = false
    private var hadWall = false, hadRadio = false
    /// This run listens to the wall. Not when the user chose radio only: then nothing here may open the microphone.
    private var usesWall = true
    private var newest: FusedReading?

    init(outlet: (any GuardOutlet)? = nil, journal: GuardJournal? = nil, patience: TimeInterval = 12) {
        self.outlet = outlet ?? PhoneOutlet(); self.journal = journal ?? GuardJournal(); self.patience = patience
    }

    /// - Parameters:
    ///   - changed: guard mode went on or off.
    ///   - record: puts a row into the real log.
    ///   - checkCanSave: `EventLog.checkCanSave()` of the real log, asked before the countdown.
    ///   - logProblem: `EventLog.problem` of the real log.
    ///   - isWallTested: whether the last wall check was passed; nil when there was none.
    ///   - finished: the user ended guard mode, with true when there were alerts. Stop measuring and show the log or the start screen.
    func connect(sensors: any GuardSenses, isDemo: @escaping () -> Bool, changed: @escaping () -> Void,
                 record: @escaping (HomeEvent) -> Void, checkCanSave: @escaping () async -> Phrase? = { nil },
                 logProblem: @escaping () -> Phrase? = { nil }, isWallTested: @escaping () -> Bool? = { nil },
                 finished: ((Bool) -> Void)? = nil) {
        senses = sensors; self.isDemo = isDemo; self.changed = changed; self.record = record
        self.checkCanSave = checkCanSave; currentLogProblem = logProblem; self.isWallTested = isWallTested; self.finished = finished
        // Whatever ended guard mode last time without a goodbye is reported now.
        journal.recover(log: record)
        interruption = journal.interruption
        outlet.withdraw(id: Self.signID)
        UNUserNotificationCenter.current().delegate = self
        UIDevice.current.isBatteryMonitoringEnabled = true
        sensors.petCalls.receive(on: DispatchQueue.main).sink { [weak self] s in
            MainActor.assumeIsolated { self?.heard(s) }
        }.store(in: &bag)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.cameBack() }
        }.store(in: &bag)
    }

    // MARK: Control

    /// Asks for what is missing, waits until the sensors deliver, then starts the countdown. `failure` says why it did not.
    func start(withoutWall: Bool = false) {
        guard !isOn, preparation == nil else { return }
        failure = nil
        stopTryingSiren()
        usesWall = !withoutWall || isDemo() || senses?.isWallOn == true
        guard !isDemo() else { begin(); return }
        preparation = .permissions
        // Whoever was measuring before goes on doing so when this is called off.
        hadWall = senses?.isWallOn ?? false; hadRadio = senses?.isRadioOn ?? false
        preparing = Task { [weak self] in await self?.prepare(withoutWall: withoutWall) }
    }

    /// The user changed their mind, or left the screen.
    func cancelPreparation() {
        guard preparation != nil else { return }
        preparing?.cancel(); preparing = nil
        preparation = nil
        letGo()
    }
    /// Stops only what `prepare` had started.
    private func letGo() {
        if !hadWall { senses?.stopWall() }
        if !hadRadio { senses?.stopRadio() }
    }

    private func prepare(withoutWall: Bool) async {
        guard let senses else { return }
        logProblem = await checkCanSave()
        _ = await outlet.askNotifications()
        let mayListen = withoutWall ? false : await outlet.askMicrophone()
        guard !Task.isCancelled else { return }
        preparation = .sensors
        if !withoutWall { senses.startWall() }
        if senses.hasRadioDevices { senses.startRadio() }
        var waited: TimeInterval = 0
        while !Task.isCancelled {
            let hasWall = senses.isWallDelivering, isLate = waited >= patience
            // Late without microphone or without an answer about Bluetooth is no reason to stay at home.
            if withoutWall || hasWall, isLate || !senses.isBluetoothAsking && (withoutWall || !mayListen || senses.isMicrophoneLive) {
                begin(); return
            }
            if !withoutWall {
                if let why = senses.wallProblem { fail(why); return }
                if case .unavailable(let why) = senses.wallState { fail(why); return }
            }
            if isLate {
                fail(Phrase("Duvar sensöründen veri gelmiyor. Telefonu yeniden başlatıp bir daha dene.",
                            "No data from the wall sensor. Restart the phone and try again."))
                return
            }
            try? await Task.sleep(for: .seconds(0.2))
            if outlet.isAppActive { waited += 0.2 }
        }
    }

    private func fail(_ why: Phrase) {
        preparation = nil; preparing = nil
        failure = why
        letGo()
    }

    private func begin() {
        preparation = nil; preparing = nil
        lastAlert = nil; alertCount = 0; lastPetCall = nil; gaps = []
        blindness = nil; isListening = false; shortfall = .empty; frozen = false; isAway = false
        finder = GapFinder(); calls = PetCalls()
        deafUntil = 0; excusedUntil = 0; lastRevival = outlet.uptime; lastSign = -.infinity
        var c = GuardMachine.Config(); c.exitDelay = isDemo() ? Self.demoExitDelay : TimeInterval(exitDelay); c.alertOnHint = hints
        machine = GuardMachine(config: c)
        machine.start(uptime: outlet.uptime)
        phase = machine.phase
        if !isDemo() {
            canLock = senses?.isMicrophoneLive ?? false
            journal.begin(at: Self.calendarNow); interruption = nil
        }
        changed()
    }

    /// Ends guard mode; the sensors stay as they are.
    func stop() { cancelPreparation(); end(.user) }

    /// "Dinlemeyi bitir".
    func finish() {
        let alerted = alertCount > 0
        stop()
        if let finished { finished(alerted) } else { senses?.stopWall(); senses?.stopRadio() }
    }

    private func end(_ how: GuardRun.End) {
        guard isOn else { return }
        let now = Self.calendarNow
        if !isDemo() {
            if let gap = finder.finish(now: now, uptime: outlet.uptime) { note(gap) }
            if let run = journal.end(at: now, how) { record(run) }
            outlet.withdraw(id: Self.signID)
            soundTurn += 1
            outlet.allowSystemSounds(false)
            outlet.holdOn(false)
        }
        interruption = journal.interruption
        machine.stop(); phase = .off; blindness = nil; isListening = false; frozen = false
        if isSounding { isSounding = false; sirenTurn += 1; outlet.stopSiren() }
        restoreBrightness(); changed()
    }

    func acknowledge() {
        // `sirenEnded` follows as soon as it is quiet.
        if isSounding { outlet.stopSiren() }
        machine.acknowledge(uptime: outlet.uptime)
        phase = machine.phase
    }
    func dismissInterruption() { journal.dismiss(); interruption = nil }

    /// The phone was locked or the app left the screen. True: guard mode goes on, so the wall sensor has to go on too.
    /// Without the microphone iOS stops the app within seconds, so guard mode ends honestly instead of pretending.
    @discardableResult func appLeft() -> Bool {
        restoreBrightness()
        cancelPreparation()
        stopTryingSiren()
        guard isOn, !isDemo() else { return false }
        if holdsMicrophone {
            isAway = true
            senses?.stopRadio()
            return true
        }
        end(.leftApp)
        outlet.post(id: UUID().uuidString, title: L("Dinleme durdu", "Guarding stopped"),
                    body: L("Mikrofon kapalı olduğu için uygulama yalnız ekranda çalışır. Devam etmek için Duvar’ı aç.",
                            "The microphone is off, so the app only works on screen. Open Duvar to go on."), sound: true, after: nil)
        return false
    }

    private func cameBack() {
        guard isAway else { return }
        isAway = false
        outlet.holdOn(false)
        if isOn, senses?.hasRadioDevices == true { senses?.startRadio() }
    }

    /// Screenshots only; reachable only while demo mode is on.
    func showDemo(alarm: Bool, at now: TimeInterval) {
        guard isDemo() else { return }
        phase = alarm ? .alarm(since: now) : .armed(since: now)
        frozen = true; isListening = true
        if alarm { lastAlert = Alert(time: .now, place: DemoScript.salon.name, certain: true, evidence: newest.map(Self.evidence) ?? .empty); alertCount = 1 }
    }

    /// iOS will let the app go on. For a few seconds after the siren the microphone is still on its way back.
    private var holdsMicrophone: Bool {
        guard let senses, usesWall, !senses.isMicrophoneDenied else { return isSounding }
        return isSounding || senses.isMicrophoneLive || senses.isWallOn && outlet.uptime < excusedUntil
    }

    private static var calendarNow: TimeInterval { Date.now.timeIntervalSinceReferenceDate }

    // MARK: Stream

    /// The phone must not take its own siren or notification sound for motion.
    func ignores(_ kind: SensorKind) -> Bool { kind == .contact && (isSounding || outlet.uptime < deafUntil) }

    /// Call twice a second with the raw reading, also while the phone is locked.
    /// - Parameter now: calendar time.
    func update(_ r: FusedReading, at now: TimeInterval, place: String?) {
        let plugged = UIDevice.current.batteryState != .unplugged
        if onCharger != plugged { onCharger = plugged }
        guard isOn else { return }
        show(r)
        newest = r
        if frozen {
            if lastAlert?.evidence.isEmpty == true { lastAlert?.evidence = Self.evidence(r) }
            return
        }
        let uptime = outlet.uptime, isReal = !isDemo()
        // The siren keeps the wall sensor off; that is not a failure to report.
        if isSounding { excuse(uptime + Self.relearn) }
        let wasLeaving = if case .leaving = phase { true } else { false }
        // The phone's own notification may shake it, so the seconds after one do not count.
        let handled = isReal && senses?.isPhoneHandled == true && !ignores(.contact)
        for action in machine.update(r, uptime: uptime, phoneHandled: handled) { perform(action, place) }
        if isReal {
            journal.beat(at: now, machine)
            keepAlive(uptime)
            let counts = machine.isWatching || machine.isBlind && !wasLeaving
            if let gap = finder.update(now: now, uptime: uptime, counts: counts, isListening: machine.isListening || uptime < excusedUntil,
                                       longestPause: machine.config.longestGap) { note(gap) }
        }
        // Which room it was may become clear a moment after the alert.
        if case .alarm = machine.phase, let place, lastAlert?.place == nil, lastAlert?.phoneMoved == false { lastAlert?.place = place }
        if phase != machine.phase { phase = machine.phase }
        if blindness != machine.blindness { blindness = machine.blindness }
        if isListening != machine.isListening { isListening = machine.isListening }
        // Learn the quiet level again now that everybody has left.
        if wasLeaving, case .settling = phase, isReal, usesWall, senses?.isWallDelivering == true { senses?.relearnWall() }
    }

    private func show(_ r: FusedReading) {
        if status != r.status { status = r.status }
        if explanation != r.explanation { explanation = r.explanation }
        let learning = r.sensors.contains { if case .calibrating = $0.verdict { true } else { false } }
        if isLearning != learning { isLearning = learning }
        let limit = Self.shortfall(r)
        if shortfall != limit { shortfall = limit }
        guard !isDemo() else { return }
        if canLock != holdsMicrophone { canLock = holdsMicrophone }
        let problem = currentLogProblem()
        if logProblem != problem { logProblem = problem }
    }

    /// "Şu an yalnız Radyo ölçüyor. Uyarı vermeye yetmez." and why the wall sensor does not, if it says so.
    private static func shortfall(_ r: FusedReading) -> Phrase {
        let kinds = r.sensors.filter(\.counts).map(\.kind)
        let wall = r.sensors.first { $0.kind == .contact }.flatMap { if case .blind(let why) = $0.verdict { why } else { nil } }
        return Phrase {
            let names = Words.list(kinds.map(\.title))
            let first = kinds.isEmpty ? L("Hiçbir sensör ölçmüyor.", "No sensor is measuring.")
                : L("Şu an yalnız \(names) ölçüyor. Uyarı vermeye yetmez.", "Only \(names) \(kinds.count == 1 ? "is" : "are") measuring now. That is not enough for an alert.")
            return [first, wall?.text].compactMap(\.self).joined(separator: " ")
        }
    }

    private func excuse(_ until: TimeInterval) {
        excusedUntil = max(excusedUntil, until)
        machine.expectBlindness(untilUptime: until)
    }

    /// The motion sensors and the microphone come back by themselves. A wall sensor that gave up does not.
    static let revival: TimeInterval = 45
    private func keepAlive(_ uptime: TimeInterval) {
        guard let senses else { return }
        let hasGivenUp = switch senses.wallState { case .unavailable, .idle: true; default: false }
        if usesWall, hasGivenUp, !isSounding, uptime - lastRevival >= Self.revival {
            lastRevival = uptime
            senses.relearnWall()
        }
        if isAway, usesWall { outlet.holdOn(!isSounding && !senses.isMicrophoneLive) }
        // If iOS stops the app, nothing here can tell. This message is always due in a few minutes and always put off again.
        if uptime - lastSign >= 60 {
            lastSign = uptime
            outlet.post(id: Self.signID, title: L("Dinleme durmuş olabilir", "Guarding may have stopped"),
                        body: L("Duvar birkaç dakikadır çalışmıyor. Devam etmek için uygulamayı aç.",
                                "Duvar has not been running for a few minutes. Open the app to go on."), sound: true, after: 200)
        }
    }
    static let signID = "guard-sign"

    private func note(_ gap: GapFinder.Gap) {
        gaps.insert(gap, at: 0)
        record(HomeEvent(id: gap.id, start: gap.start, end: gap.end, sensors: [], certain: true, duringGuard: true, note: .gap))
    }

    private func perform(_ action: GuardMachine.Action, _ place: String?) {
        switch action {
        case .armed: break
        case .alert(let certain):
            lastAlert = Alert(time: .now, place: place, certain: certain, evidence: newest.map(Self.evidence) ?? .empty); alertCount += 1
            guard !isDemo() else { return }
            alarm(title: certain ? L("Hareket var", "Movement") : L("Hareket olabilir", "Maybe movement"),
                  body: place.map { L("\($0). Ayrıntı günlükte.", "\($0). Details are in the log.") }
                      ?? L("Yer bilinmiyor. Ayrıntı günlükte.", "Place not known. Details are in the log."))
        case .phoneMoved:
            lastAlert = Alert(time: .now, place: nil, certain: true, phoneMoved: true); alertCount += 1
            guard !isDemo() else { return }
            let now = Self.calendarNow
            record(HomeEvent(start: now, end: now, sensors: [.contact], certain: true, duringGuard: true, note: .phoneMoved))
            alarm(title: L("Telefon yerinden oynadı", "The phone was moved"),
                  body: L("Evi dinleyen telefon kıpırdadı. Ayrıntı günlükte.", "The phone that guards the home was moved. Details are in the log."))
        case .cannotAlert: tell(title: L("Uyarı veremiyor", "Cannot alert"), body: shortfall.text)
        case .blind:
            tell(title: L("Ölçüm yok", "No reading"), body: explanation + " " + L("Duvar kendiliğinden yeniden dener.", "Duvar keeps trying."))
        case .sightRestored: tell(title: L("Ölçüm geri geldi", "Readings are back"), body: L("Kesinti günlükte.", "The gap is in the log."), sound: false)
        }
    }

    /// "Duvar hareket gösterdi. O sırada: Kedi (kamera)."
    static func evidence(_ r: FusedReading) -> Phrase {
        let kinds = r.agreeing, seen = r.seen
        return Phrase {
            var out: [String] = []
            if !kinds.isEmpty { out.append(L("\(Words.list(kinds.map(\.title))) hareket gösterdi.", "\(Words.list(kinds.map(\.title))) showed movement.")) }
            if !seen.isEmpty { out.append(L("O sırada: \(Words.list(seen.map(\.title))).", "At that time: \(Words.list(seen.map(\.title))).")) }
            return out.joined(separator: " ")
        }
    }

    private func alarm(title: String, body: String) {
        tell(title: title, body: body, sound: !loud)
        if loud { sound(orElse: { [weak self] in self?.tell(title: title, body: body) }) }
    }

    /// Whoever hears a bark cannot know whose dog it is, so it is only told, never an alarm.
    private func heard(_ subject: RadarKit.Subject) {
        guard pets, isWatching, !isDemo(), !ignores(.contact), calls.hear(subject, uptime: outlet.uptime) else { return }
        lastPetCall = PetCall(time: .now, subject: subject)
        tell(title: subject == .cat ? L("Kedi sesi sürüyor", "A cat keeps calling") : L("Köpek sesi sürüyor", "A dog keeps barking"),
             body: L("Son bir dakikada birkaç kez duyuldu.", "Heard several times in the last minute."))
    }

    // MARK: Sound

    /// The wall sensor needs this long after a restart to learn the quiet level and to be trusted again.
    private static let relearn: TimeInterval = 15

    private func sound(orElse failed: @escaping () -> Void) {
        guard !isSounding else { return }
        // The wall sensor stays on, so that the microphone is still ours afterwards; what it feels meanwhile is ignored.
        isSounding = true
        sirenTurn += 1
        let turn = sirenTurn
        outlet.playSiren(seconds: Siren.length) { [weak self] played in
            guard let self, self.sirenTurn == turn, self.isSounding else { return }
            self.sirenEnded()
            if !played { failed() }
        }
    }
    private func sirenEnded() {
        isSounding = false
        deafUntil = outlet.uptime + 2
        excuse(outlet.uptime + Self.relearn)
        if usesWall { senses?.relearnWall() }
    }

    /// Three seconds on the setup screen, to hear how loud it really is.
    func trySiren() {
        guard !isOn, preparation == nil, !isTryingSiren else { return }
        isTryingSiren = true
        outlet.playSiren(seconds: 3) { [weak self] _ in self?.isTryingSiren = false }
    }
    func stopTryingSiren() {
        guard isTryingSiren else { return }
        isTryingSiren = false
        outlet.stopSiren()
    }

    // MARK: Setup

    /// Looks at everything the setup screen shows. Asks for nothing. Cheap enough to call every second.
    func refresh() async {
        guard !isDemo(), let senses else { return }
        var r = GuardReadiness()
        r.areNotificationsAllowed = await outlet.areNotificationsAllowed()
        r.onCharger = UIDevice.current.batteryState != .unplugged
        r.wallProblem = senses.wallProblem; r.wallNeedsPermission = senses.wallNeedsPermission
        r.isWallTested = isWallTested()
        r.isMicrophoneDenied = senses.isMicrophoneDenied
        r.hasRadioDevices = senses.hasRadioDevices; r.isBluetoothDenied = senses.isBluetoothDenied
        r.loud = loud; r.hints = hints; r.logProblem = currentLogProblem() ?? logProblem
        let session = AVAudioSession.sharedInstance()
        r.volume = session.outputVolume
        r.otherOutput = session.currentRoute.outputs.first { ![.builtInSpeaker, .builtInReceiver].contains($0.portType) }?.portName
        if r != readiness { readiness = r }
    }

    // MARK: Notifications

    private func tell(title: String, body: String, sound: Bool = true) {
        guard !isDemo() else { return }
        if sound {
            deafUntil = max(deafUntil, outlet.uptime + 4)
            // iOS keeps its sounds and vibration off while the microphone is open. It is allowed for this message only: left
            // on, every message to any app would shake the phone, and that looks like movement.
            soundTurn += 1
            let turn = soundTurn
            outlet.allowSystemSounds(true)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard let self, self.soundTurn == turn else { return }
                self.outlet.allowSystemSounds(false)
            }
        }
        outlet.post(id: UUID().uuidString, title: title, body: body, sound: sound, after: nil)
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    // MARK: Screen

    private var screen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }
    func dim() {
        guard let screen, brightness == nil else { return }
        brightness = screen.brightness; screen.brightness = 0.01
    }
    func restoreBrightness() {
        if let brightness { screen?.brightness = brightness }
        brightness = nil
    }
    var isDimmed: Bool { brightness != nil }
}
