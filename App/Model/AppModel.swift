import SwiftUI
import Combine
import RadarKit
import ContactCore

/// Connects engines, fusion, logs, guard mode and demo mode. Main thread only.
///
/// It publishes only what changes because somebody did something. Live values are in `live`, `states` and `markers`.
@MainActor final class AppModel: ObservableObject {
    // Where the user is.
    @Published var tab = AppTab.live { didSet { screenChanged() } }
    @Published var livePath: [Route] = [] { didSet { screenChanged() } }
    @Published var toolsPath: [Route] = [] { didSet { screenChanged() } }
    @Published var filter = DiaryEntry.Filter.all
    @Published var cover: Cover?
    /// Opens a sheet once, for screenshots.
    @Published var wantsSheet: String?

    @Published private(set) var isDemo = false
    @Published private(set) var home: HomePlan?
    @Published private(set) var controls = Controls()
    /// A walk with the X-ray camera was cut short and can go on.
    @Published private(set) var hasUnfinishedScan = false

    /// What the buttons on Canlı depend on.
    struct Controls: Equatable {
        /// Something is measuring and can be stopped.
        var isMeasuring = false
        /// The wall sensor is switched on.
        var isWallOn = false
        /// The wall sensor cannot work without this, and only the user can change it.
        var blockedBy: Permission?
        /// What the last test said about the spot where the phone stands.
        var check: WallCheck?
        /// A meow or a bark would be noticed now.
        var hears = false
        /// Only the user can change that.
        var isMicrophoneDenied = false
        /// The room phone's camera is watching.
        var sees = false
    }

    let live = LiveReading(), states = EngineStates(), markers = Markers()
    let language: LanguageStore
    let sensors = Sensors()
    let guardian = GuardController()
    let checks: WallCheckStore
    let trials: TrialRecorder
    let options: LaunchOptions
    var log: EventLog { isDemo ? demoLog : liveLog }
    var pets: PetJournal { isDemo ? demoPets : livePets }

    private let liveLog: EventLog, demoLog = EventLog(url: nil)
    private let livePets: PetJournal, demoPets = PetJournal(url: nil, isDemo: true)
    /// Rooms of the scan module's sample home, once it has arrived.
    private var sampleRooms: Set<UUID> = []
    private var fusion = FusionEngine()
    private var grouper = EventGrouper()
    private var livePlan: FloorPlan?
    private var liveSubjects: [TrackedSubject] = []
    private var bag: Set<AnyCancellable> = []
    private var ticker: Timer?
    private var script = DemoScript()
    /// Moment at which the demo story began; earlier than the real start with `-demoTime`.
    private var demoStart: TimeInterval = 0
    /// What was switched on when the app left the screen, and when the demo began.
    private var resume: Set<SensorKind> = [], beforeDemo: Set<SensorKind> = []
    private var keepsAwake = false
    private var isAway = false
    /// The demo ends as soon as the wall check has left the screen.
    private var endsDemo = false
    private var visible: Route?

    private var now: TimeInterval { Date.now.timeIntervalSinceReferenceDate }

    /// `keeps: false` forgets everything at the end, for tests.
    init(options: LaunchOptions, keeps: Bool = true) {
        self.options = options
        // First of all: from here on everything speaks the chosen language.
        language = LanguageStore(force: options.language)
        liveLog = EventLog(url: keeps ? EventLog.defaultURL : nil)
        livePets = PetJournal(url: keeps ? PetJournal.defaultURL : nil)
        checks = WallCheckStore(url: keeps ? WallCheckStore.defaultURL : nil)
        trials = keeps ? TrialRecorder() : TrialRecorder(folder: .temporaryDirectory.appending(path: UUID().uuidString))
        connect(Array(sensors.all.values))
        sensors.contact.checks = checks
        sensors.contact.heard.sink { [weak self] s in
            MainActor.assumeIsolated { if let self, s.simulated == self.isDemo { self.heard(s.sound, at: s.date) } }
        }.store(in: &bag)
        trials.$isOn.sink { [weak self] on in MainActor.assumeIsolated { self?.sensors.contact.sendsTrialRows = on } }.store(in: &bag)
        sensors.contact.trialRows.sink { [weak self] r in MainActor.assumeIsolated { self?.trials.record(r) } }.store(in: &bag)
        guardian.connect(sensors: sensors, isDemo: { [weak self] in self?.isDemo ?? false },
                         changed: { [weak self] in self?.updateIdleTimer() },
                         record: { [weak self] e in self?.write(e, to: \.liveLog) },
                         checkCanSave: { [weak self] in await self?.liveLog.checkCanSave() },
                         logProblem: { [weak self] in self?.liveLog.problem },
                         isWallTested: { [weak self] in self.flatMap { $0.isDemo ? true : $0.sensors.contact.check?.isPassed } },
                         finished: { [weak self] alerted in self?.guardFinished(alerted) })
        guardian.$phase.removeDuplicates().sink { [weak self] p in
            MainActor.assumeIsolated { if case .leaving(let until) = p { self?.guardStarted(leavingUntil: until) } }
        }.store(in: &bag)
        // Common mode: a finger scrolling the screen must not stop the measuring.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] t in
            MainActor.assumeIsolated { if let self { self.tick() } else { t.invalidate() } }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
        if options.demo { startDemo(at: options.demoTime) }
        if let name = options.screen { open(name) }
        else if !options.demo, !UserDefaults.standard.bool(forKey: Self.launchedKey) { cover = .firstLaunch(.language) }
        speak()
    }

    /// The camera and scan modules, which the first picture does not need.
    func makeRest() {
        let new = sensors.makeRest()
        guard !new.isEmpty else { return }
        connect(new)
        sensors.xray.floorPlan.receive(on: DispatchQueue.main).sink { [weak self] p in
            MainActor.assumeIsolated { self?.received(p) }
        }.store(in: &bag)
        sensors.xray.$unfinished.map { if case .draft? = $0 { true } else { false } }.removeDuplicates().sink { [weak self] has in
            MainActor.assumeIsolated { if let self, has != self.hasUnfinishedScan { self.hasUnfinishedScan = has } }
        }.store(in: &bag)
        sensors.link.trackedSubjects.receive(on: DispatchQueue.main).sink { [weak self] s in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.liveSubjects = s
                guard !self.isDemo else { return }
                self.sensors.xray.show(s)
                self.showMarkers()
            }
        }.store(in: &bag)
        bag.formUnion(sensors.connectModules(plan: { [weak self] in self?.livePlan }))
    }

    private func connect(_ engines: [EngineHandle]) {
        for engine in engines {
            let kind = engine.kind
            engine.states.sink { [weak self] s in MainActor.assumeIsolated { self?.changed(kind, s) } }.store(in: &bag)
            engine.evidence.sink { [weak self] e in MainActor.assumeIsolated { self?.received(e) } }.store(in: &bag)
        }
    }

    // MARK: Language

    /// Changes words and nothing else: no engine is started, stopped or asked.
    func setLanguage(_ l: AppLanguage) {
        guard l != language.current else { return }
        language.current = l
        speak()
        // The demo's rooms have names of their own.
        if isDemo { if sampleRooms.isEmpty { stage(DemoScript.plan(at: now)) } else { sensors.xray.loadSample() } }
        tick()
    }

    /// VoiceOver reads the app in the app's language, not in the phone's.
    private func speak() { UIApplication.shared.accessibilityLanguage = language.current.locale.identifier(.bcp47) }

    // MARK: Input

    private func changed(_ kind: SensorKind, _ state: SensorState) {
        states.set(kind, state)
        if !isDemo { fusion.setState(kind, state) }
        refreshControls()
        updateIdleTimer()
    }

    private func received(_ p: FloorPlan?) {
        guard let p, p.simulated else {
            // Whatever was lined up with a deleted scan no longer fits anything.
            if p == nil, livePlan != nil { sensors.link.viewerWorldDidReset() }
            livePlan = p; showPlan()
            sensors.link.viewerHasScan = p != nil
            if let p { sensors.radio.adoptRooms(p.rooms.map(\.room)) }
            return
        }
        // A sample home is never shown as if it had been scanned. It only becomes the stage of the demo.
        if isDemo, !p.rooms.isEmpty { sampleRooms = Set(p.rooms.map(\.id)); stage(p) }
    }

    func received(_ e: Evidence) {
        guard !isDemo, !e.simulated, !guardian.ignores(e.kind) else { return }
        var e = e
        if e.kind == .contact, e.subject == nil { e.subject = sensors.animalVoice() }
        fusion.ingest(e, at: now)
        grouper.note(e)
        tintRoom(e)
        if e.kind == .contact { return } // sends its sounds and numbers apart, each once
        if let m = livePets.note(e, roomName: roomName) { trials.remember(HomeEvent(m)) }
        trials.record(e)
    }

    /// The microphone recognised a sound: one call for each time it was made.
    func heard(_ sound: HouseholdSound, at date: Date) {
        guard let pet = sound.subject, let m = pets.note(pet, .sound, at: date.timeIntervalSinceReferenceDate, simulated: isDemo) else { return }
        trials.remember(HomeEvent(m))
    }

    /// Lets the see-through view tint a room that another sensor named.
    private func tintRoom(_ e: Evidence) {
        guard let room = e.roomID, e.showsMotion, !e.simulated || sampleRooms.contains(room) else { return }
        sensors.xray.setRoomMotion(roomID: room, level: e.motion, source: e.kind, time: e.time)
    }

    func tick() {
        let now = now
        if isDemo {
            let t = now - demoStart
            play(t, at: now)
            for e in script.evidence(at: t, now: now) { tintRoom(e) }
            let subjects = script.subjects(at: t, now: now)
            markers.show(subjects)
            sensors.xray.show(subjects)
        } else if markers.subjects.contains(where: { now - $0.time > Self.subjectLife }) {
            showMarkers()
        }
        let r = fusion.evaluate(at: now)
        live.show(.init(reading: r, place: place(r)))
        trials.status = r.status
        if let event = grouper.update(r.withoutPaths, at: now, guarding: guardian.isWatching, roomName: roomName) { write(event, to: \.log) }
        guardian.update(r, at: now, place: place(r)?.text)
        refreshControls()
        // Engines may touch the idle timer too; the shell has the last word.
        updateIdleTimer()
    }

    private func write(_ e: HomeEvent, to log: KeyPath<AppModel, EventLog>) {
        self[keyPath: log].upsert(e, now: now)
        trials.remember(e)
    }

    /// A located person or animal older than this is no longer drawn on the plan.
    static let subjectLife: TimeInterval = 5
    private func showMarkers() {
        guard !isDemo else { return }
        markers.show(liveSubjects.filter { now - $0.time <= Self.subjectLife })
    }
    private func showPlan(_ sample: FloorPlan? = nil) {
        let new = (isDemo ? sample : livePlan).flatMap { $0.isEmpty ? nil : HomePlan($0) }
        if new != home { home = new }
    }

    private func roomName(_ id: UUID) -> String? {
        home?.plan.rooms.first { $0.id == id }?.room.name ?? (isDemo ? nil : sensors.roomName(id))
    }
    private func place(_ r: FusedReading) -> Place? {
        let rooms = r.watchedRooms.compactMap(roomName)
        if !rooms.isEmpty { return .rooms(rooms) }
        let paths = r.roomIDs.compactMap(roomName)
        return paths.isEmpty ? nil : .path(paths)
    }

    // MARK: Measuring

    /// The wall sensor alone; radio joins when the user has chosen devices for it.
    func startMeasuring() {
        resume = []
        sensors.start(.contact)
        if sensors.hasRadioDevices { sensors.start(.radio) }
        refreshControls()
    }
    func stopMeasuring() {
        resume = []
        sensors.stopAll()
        finishEvent()
        refreshControls()
    }

    private func finishEvent() {
        if let e = grouper.finish() { write(e, to: \.log) }
        save()
    }
    private func save() { log.save(); pets.save(); trials.save() }

    private func refreshControls() {
        var c = Controls()
        c.isMeasuring = SensorKind.allCases.contains(where: sensors.isMeasuring)
        c.isWallOn = sensors.isMeasuring(.contact)
        c.check = sensors.contact.check
        c.blockedBy = !isDemo && Permission.motion.status == .denied ? .motion : nil
        c.hears = sensors.state(.contact) == .running && sensors.contact.microphoneNote == nil && sensors.contact.recognisesSounds
        c.isMicrophoneDenied = !isDemo && Permission.microphone.status == .denied
        c.sees = sensors.state(.camera) == .running
        if isDemo { c.hears = true; c.sees = true }
        if c != controls { controls = c }
    }

    private func updateIdleTimer() {
        // The camera engine also counts while its own screen is open: somebody is watching it connect.
        let wanted = guardian.isOn || (!isDemo && controls.isMeasuring) || sensors.holdsCamera
            || (visible == .link && sensors.isOn(.camera))
        // Switched off only by whoever switched it on: the room phone keeps its own screen awake.
        if wanted { UIApplication.shared.isIdleTimerDisabled = true }
        else if keepsAwake { UIApplication.shared.isIdleTimerDisabled = false }
        keepsAwake = wanted
    }

    // MARK: App life

    func enterBackground() {
        isAway = true
        // The demo has nothing to bring back: its own screens start again when they are looked at.
        resume = isDemo || guardian.isOn ? [] : sensors.worthResuming
        if guardian.appLeft() {
            // Guard mode goes on behind the locked screen, with everything it needs.
            for kind in [SensorKind.sonar, .xray] where sensors.isOn(kind) { sensors.stop(kind) }
            save()
            return
        }
        sensors.stopAll()
        finishEvent()
        if isDemo { sensors.demoSonar.stop() }
        keepsAwake = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Also called after a glance at Control Centre, when nothing was stopped.
    func enterForeground() {
        guard isAway else { return }
        isAway = false
        let back = resume
        resume = []
        guard !isDemo else { if let visible { opened(visible) }; return }
        for kind in [SensorKind.contact, .radio, .camera] where back.contains(kind) { sensors.start(kind) }
        refreshControls()
    }

    // MARK: Demo

    func startDemo(at offset: TimeInterval = 0) {
        guard !isDemo else { return }
        makeRest()
        guardian.stop()
        let running = sensors.worthResuming
        stopMeasuring()
        beforeDemo = running
        isDemo = true; trials.isDemo = true
        demoStart = now - offset
        stage(DemoScript.plan(at: now))
        sensors.all.values.forEach { $0.setDemo?(true) }
        if let visible { opened(visible) }
        refreshControls()
    }

    /// Sets the demo story in a home and replays it up to now through the same fusion and logs, so that status, plan,
    /// log and the see-through view tell one consistent story. Runs again when the scan module's sample home is ready.
    private func stage(_ home: FloorPlan) {
        showPlan(home); script = DemoScript(plan: home)
        fusion = FusionEngine(simulated: true); grouper = EventGrouper(); demoLog.deleteAll()
        // Two older moments, so that the cards have something to say before the story gets there.
        demoPets.deleteAll()
        for (pet, ago, count) in [(RadarKit.Subject.dog, 47.0 * 60, 3), (.cat, 6 * 60, 2)] {
            for i in 0..<count { demoPets.note(pet, .sound, at: now - ago + Double(i) * 8, simulated: true) }
        }
        // A demo that has run for long is not told again from its beginning.
        for at in stride(from: max(demoStart, now - 600), to: now, by: 0.5) {
            play(at - demoStart, at: at)
            if let e = grouper.update(fusion.evaluate(at: at).withoutPaths, at: at, roomName: roomName) { demoLog.upsert(e, now: at) }
        }
        tick()
    }

    /// Seconds since the story began.
    var demoTime: TimeInterval { now - demoStart }

    /// One moment of the story, `t` seconds after its beginning.
    private func play(_ t: TimeInterval, at: TimeInterval) {
        for (k, s) in script.states(at: t) { fusion.setState(k, s) }
        for e in script.evidence(at: t, now: at) { fusion.ingest(e, at: at); grouper.note(e); demoPets.note(e, roomName: roomName) }
    }

    /// Guard mode in the demo starts in the quiet part of the story, just early enough to arm before somebody walks.
    private func guardStarted(leavingUntil until: TimeInterval) {
        guard isDemo else { return }
        let delay = max(0, until - Uptime.now)
        demoStart = now - (DemoScript.length + 4 - delay)
    }

    /// The user ended guard mode.
    private func guardFinished(_ alerted: Bool) {
        if !isDemo { stopMeasuring() }
        toolsPath = []
        if alerted { showDiary(.guardMode) } else { tab = .live }
    }

    func stopDemo() {
        guard isDemo else { return }
        // Its made-up wall check goes first: on its way out it stops the wall sensor, which may be measuring for real by then.
        guard cover != .wallCheck else { endsDemo = true; wallCheckClosed(); return }
        guardian.stop()
        sensors.demoSonar.stop()
        sensors.all.values.forEach { $0.setDemo?(false) }
        isDemo = false; trials.isDemo = false; resume = []
        fusion = FusionEngine(); grouper = EventGrouper()
        for (k, s) in states.all { fusion.setState(k, s) }
        demoLog.deleteAll(); demoPets.deleteAll(); sampleRooms = []
        markers.show([]); showPlan(); showMarkers()
        // What the user had running before the demo goes on.
        let back = beforeDemo
        beforeDemo = []
        for kind in [SensorKind.contact, .radio, .camera] where back.contains(kind) { sensors.start(kind) }
        refreshControls()
        tick()
    }

    // MARK: What the user says about the log

    func setLabel(_ label: TrialLabel?, who: TrialSubject?, for entry: DiaryEntry) {
        switch entry {
        case .event(let e): log.setLabel(label, for: e.id); if let label { trials.save(label, who: who, about: e) }
        case .pet(let m): pets.setLabel(label, for: m.id); if let label { trials.save(label, who: .pet, about: HomeEvent(m)) }
        }
    }

    /// "Bir şeyi kaçırdı": a row of its own, and the numbers of the last minute when test data is on.
    func noteMissed(_ who: TrialSubject) {
        log.upsert(HomeEvent(start: now, end: now, sensors: [], certain: false, label: .missed), now: now)
        trials.save(.missed, who: who, at: now)
    }

    func deleteDiary() { log.deleteAll(); pets.deleteAll() }

    /// A tap on the case would be felt by the wall sensor, so the phone stays still while that measures.
    func confirmWithTap() {
        guard !sensors.isOn(.contact) else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    // MARK: Wall check

    private var checkBefore: UUID?
    func openWallCheck() {
        checkBefore = checks.latest?.id
        trials.beginCheck(at: now)
        cover = .wallCheck
    }
    func wallCheckClosed() {
        if let c = checks.latest, c.id != checkBefore { trials.finishCheck(c) } else { trials.cancelCheck() }
        if cover == .wallCheck { cover = nil }
        refreshControls()
    }

    /// The wall check has left the screen and let go of the sensor.
    func wallCheckGone() {
        guard endsDemo else { return }
        endsDemo = false
        stopDemo()
    }

    // MARK: Navigation

    /// Pushes a screen in the tab the user is in; Günlük has none of its own.
    func show(_ route: Route) {
        switch tab {
        case .live where livePath.last != route: livePath.append(route)
        case .tools where toolsPath.last != route: toolsPath.append(route)
        case .diary: toolsPath = [route]; tab = .tools
        default: break
        }
    }
    func showDiary(_ f: DiaryEntry.Filter) { filter = f; tab = .diary }

    private static let launchedKey = "firstLaunchDone"
    func finishFirstLaunch() {
        UserDefaults.standard.set(true, forKey: Self.launchedKey)
        cover = nil
    }

    private func screenChanged() {
        let new: Route? = switch tab { case .live: livePath.last; case .tools: toolsPath.last; case .diary: nil }
        guard new != visible else { return }
        let old = visible
        visible = new
        if let old { closed(old) }
        if let new { opened(new) }
    }

    private func opened(_ route: Route) {
        guard isDemo else { return }
        switch route {
        case .contact: sensors.contact.start()
        case .radio: sensors.radio.start()
        case .sonar: sensors.demoSonar.start()
        default: break
        }
    }
    /// Sonar makes sound and AR heats the phone; neither goes on behind another screen.
    private func closed(_ route: Route) {
        guard !isDemo else {
            if route == .contact { sensors.contact.stop() }
            if route == .radio { sensors.radio.stop() }
            if route == .sonar { sensors.demoSonar.stop() }
            return
        }
        if route == .sonar, sensors.isOn(.sonar) { sensors.sonar.fadeOut() }
        if route == .xray { sensors.stop(.xray) }
        // A phone without a partner has nothing to look for; left on, it would only keep searching.
        if route == .link, !sensors.link.isPaired { sensors.stop(.camera) }
    }

    private func open(_ name: String) {
        if Route(rawValue: name) != nil || isDemo { makeRest() }
        switch name {
        case "home", "live": break
        case "language", "first", "guide": cover = .firstLaunch(.language)
        case "choices": cover = .firstLaunch(.choices)
        case "wallcheck": openWallCheck()
        case "why", "event", "missed": tab = name == "why" ? .live : .diary; wantsSheet = name
        case "diary", "log": tab = .diary
        case "diary-pets": showDiary(.pets)
        case "diary-movement": showDiary(.movement)
        case "diary-guard": showDiary(.guardMode)
        case "tools": tab = .tools
        case "guard-running", "guard-alarm":
            if isDemo { guardian.showDemo(alarm: name == "guard-alarm", at: now) }
        case "guard-start":
            #if DEBUG
            guardian.start()
            #else
            if isDemo { guardian.start() }
            #endif
        #if DEBUG
        case "measuring": startMeasuring()
        #endif
        default: if let r = Route(rawValue: name) { tab = .tools; toolsPath = [r] }
        }
    }
}

private extension HomeEvent {
    /// A pet moment as a row that test data can be saved about.
    init(_ m: PetMoment) {
        self.init(id: m.id, start: m.first, end: m.last, sensors: [m.source == .camera ? .camera : .contact],
                  subjects: [NamedSubject(m.subject, m.source)], certain: true)
    }
}
