import AVFAudio
import Combine
import Foundation
import Testing
import ContactCore
import RadarKit
@testable import WallRadar

/// The shell with the real engines. Nothing here needs a sensor to work: what counts is what is switched on.
/// Left out where the microphone is allowed, so that no test ever listens to the room. Asked for the first time, iOS shows its
/// question and nobody answers; `xcrun simctl privacy <device> revoke microphone com.example.wallradar` keeps that away too.
@MainActor @Suite(.serialized, .enabled(if: AVAudioApplication.shared.recordPermission != .granted)) struct ShellTests {
    private func app(_ args: String...) -> AppModel { AppModel(options: LaunchOptions(["-language", "tr"] + args), keeps: false) }
    private var now: TimeInterval { Date.now.timeIntervalSinceReferenceDate }

    // MARK: What runs

    /// recovery-1
    @Test func nothingStartsByItselfAfterTheDemo() {
        let app = app("-demo")
        app.tab = .tools; app.toolsPath = [.contact]
        #expect(app.sensors.isOn(.contact))
        app.enterBackground(); app.enterForeground()
        app.stopDemo()
        app.enterForeground()
        #expect(app.sensors.on.isEmpty)
    }

    /// recovery-2
    @Test func whatWasSwitchedOnComesBackEvenIfItDidNotWork() {
        let app = app()
        app.sensors.start(.contact); app.sensors.start(.radio)
        app.enterBackground()
        #expect(app.sensors.on.isEmpty)
        app.enterForeground()
        #expect(app.sensors.on == [.contact, .radio])
        app.stopMeasuring()
        app.enterBackground(); app.enterForeground()
        #expect(app.sensors.on.isEmpty)
    }

    /// recovery-3
    @Test func radioWithoutDevicesIsNotStarted() {
        let app = app()
        #expect(!app.sensors.hasRadioDevices)
        app.startMeasuring()
        #expect(app.sensors.on == [.contact])
        app.sensors.start(.radio); app.sensors.stop(.contact)
        app.tick()
        #expect(!app.controls.isMeasuring && !app.controls.isWallOn)
        app.stopMeasuring()
    }

    /// recovery-3
    @Test func theWallSensorComesBackAfterSonar() {
        let app = app()
        app.makeRest()
        app.sensors.start(.contact)
        app.tab = .tools; app.toolsPath = [.sonar]
        app.sensors.sonar.onWillStart?()
        #expect(!app.sensors.isOn(.contact))
        app.sensors.sonar.onDidStop?()
        #expect(app.sensors.isOn(.contact))
        // Stopped by the user meanwhile, it stays off.
        app.sensors.sonar.onWillStart?()
        app.stopMeasuring()
        app.sensors.sonar.onDidStop?()
        #expect(!app.sensors.isOn(.contact))
        // Left while sonar plays, the wall comes back and sonar does not.
        app.sensors.start(.contact)
        app.sensors.sonar.onWillStart?()
        app.enterBackground()
        app.sensors.sonar.onDidStop?()
        #expect(app.sensors.on.isEmpty)
        app.enterForeground()
        #expect(app.sensors.on == [.contact])
        app.stopMeasuring()
    }

    /// walk-9
    @Test func measuringGoesOnAfterTheDemo() {
        let app = app()
        app.sensors.start(.contact)
        app.startDemo()
        #expect(!app.sensors.isOn(.contact))
        app.stopDemo()
        #expect(app.sensors.on == [.contact])
        app.stopMeasuring()
    }

    /// Left open, the made-up check would stand still for ever: its sensor is off.
    @Test func closingTheDemoClosesItsWallCheckFirst() {
        let app = app()
        app.sensors.start(.contact)
        app.startDemo()
        app.openWallCheck()
        app.stopDemo()
        #expect(app.cover == nil && app.isDemo && !app.sensors.isOn(.contact))
        app.wallCheckGone()
        #expect(!app.isDemo && app.sensors.isOn(.contact))
        // Closed in the usual way, it ends nothing.
        app.startDemo(); app.openWallCheck(); app.wallCheckClosed(); app.wallCheckGone()
        #expect(app.isDemo)
        app.stopDemo(); app.stopMeasuring()
    }

    /// Control Centre makes the app inactive and active again without ever leaving the screen.
    @Test func aGlanceAtControlCentreStartsNothing() {
        let app = app("-demo", "-screen", "contact")
        app.sensors.contact.stop()
        app.enterForeground()
        #expect(!app.sensors.isOn(.contact))
        app.enterBackground(); app.enterForeground()
        #expect(app.sensors.isOn(.contact))
        app.stopDemo()
    }

    /// walk-10: a short countdown, then the steps of the story, whatever time to leave is set for real use.
    @Test func demoGuardArmsBeforeSomebodyWalks() {
        let app = app("-demo")
        let before = app.guardian.exitDelay
        app.guardian.exitDelay = 60
        defer { app.guardian.exitDelay = before }
        app.guardian.start()
        guard case .leaving(let until) = app.guardian.phase else { Issue.record("no countdown"); return }
        #expect(until - Uptime.now <= 5)
        let atArming = (app.demoTime + until - Uptime.now).truncatingRemainder(dividingBy: DemoScript.length)
        #expect(atArming > 3 && atArming < 5)
        app.guardian.stop()
    }

    // MARK: Language

    @Test func aNewLanguageTouchesNoEngine() {
        let app = app()
        app.makeRest()
        app.sensors.start(.contact)
        app.tab = .tools; app.toolsPath = [.settings]; app.livePath = [.radio]
        app.tick()
        var touched = 0
        let bag = [app.sensors.contact.objectWillChange.sink { touched += 1 }, app.sensors.radio.objectWillChange.sink { touched += 1 },
                   app.sensors.link.objectWillChange.sink { touched += 1 }, app.sensors.sonar.objectWillChange.sink { touched += 1 }]
        app.stopMeasuring(); touched = 0
        let turkish = app.live.picture.reading.explanation
        app.setLanguage(.english)
        defer { app.setLanguage(.turkish) }
        #expect(touched == 0)
        #expect(app.tab == .tools && app.toolsPath == [.settings] && app.livePath == [.radio])
        #expect(app.live.picture.reading.explanation != turkish)
        #expect(Route.settings.title == "Settings" && AppTab.live.title == "Live")
        withExtendedLifetime(bag) {}
    }

    @Test func theDemoIsRetoldInTheNewLanguage() {
        let app = app("-demo", "-demoTime", "33")
        #expect(app.log.events.isEmpty == false)
        app.setLanguage(.english)
        defer { app.setLanguage(.turkish) }
        #expect(app.isDemo)
        #expect(app.live.picture.reading.explanation.contains("movement"))
    }

    // MARK: Smoothness

    /// smooth-2: ages that nobody can tell apart, twice a second for a minute.
    @Test func theReadingIsPublishedOnlyWhenItLooksDifferent() {
        let live = LiveReading()
        var count = 0
        let bag = live.objectWillChange.sink { count += 1 }
        var r = FusedReading.none(at: 0)
        r.status = .calm
        for i in 0..<120 { r.age = 0.1 + Double(i % 3) * 0.4; live.show(.init(reading: r, place: nil)) }
        #expect(count == 1)
        withExtendedLifetime(bag) {}
    }

    /// smooth-1 and smooth-2: neither a walking cat nor learning redraws the screens, only the views that show them.
    @Test func liveValuesDoNotPublishTheApp() {
        let app = app()
        app.tick()
        var count = 0
        let bag = app.objectWillChange.sink { count += 1 }
        for i in 0..<50 {
            app.markers.show([TrackedSubject(subject: .cat, position: [Float(i), 0, 0], height: 0.3, outline: [], time: now, confidence: 1)])
            app.states.set(.radio, .calibrating(Double(i) / 50))
            app.tick()
        }
        #expect(count == 0)
        withExtendedLifetime(bag) {}
    }

    @Test func learningCountsInWholePercent() {
        let states = EngineStates()
        var count = 0
        let bag = states.objectWillChange.sink { count += 1 }
        for i in 0...1000 { states.set(.contact, .calibrating(Double(i) / 1000)) }
        #expect(count <= 101)
        withExtendedLifetime(bag) {}
    }

    // MARK: Honesty

    @Test func radioNamesAPathAndNoPlace() {
        let salon = UUID(), kitchen = UUID()
        /// Six seconds of radio pointing at the living room and a camera that looks into `room`.
        func reading(cameraIn room: UUID, moving: Bool) -> FusedReading {
            var fusion = FusionEngine()
            for i in 0..<12 {
                let t = Double(i) / 2
                fusion.ingest(Evidence(kind: .radio, time: t, motion: 0.9, confidence: 0.9, detail: .empty, roomID: salon), at: t)
                fusion.ingest(Evidence(kind: .camera, time: t, motion: moving ? 0.9 : 0.05, confidence: 0.9, detail: .empty, roomID: room), at: t)
                _ = fusion.evaluate(at: t)
            }
            return fusion.evaluate(at: 6)
        }
        #expect(reading(cameraIn: kitchen, moving: true).watchedRooms == [kitchen])
        // The camera looks into the living room but sees nothing there: the room is still radio's guess.
        let r = reading(cameraIn: salon, moving: false)
        #expect(r.roomIDs == [salon] && r.watchedRooms.isEmpty && r.withoutPaths.roomIDs.isEmpty)
        #expect(Place.path(["Salon"]).text == "Sinyal yolu: Salon")
    }

    // MARK: Pets

    @Test func everySoundCountsOnce() {
        let app = app(), start = Date.now
        app.heard(.dogBark, at: start)
        app.heard(.doorSlam, at: start + 1)
        app.heard(.dogBark, at: start + 3)
        #expect(app.pets.last(source: .sound)?.count == 2)
        #expect(app.pets.moments.count == 1)
    }

    /// The neighbour's dog barked last, but the cat is what its owner looks for.
    @Test func theCardNamesBothAnimals() throws {
        let app = app(), start = Date.now
        app.heard(.catMeow, at: start - 300)
        #expect(app.pets.line(try #require(app.pets.last(source: .sound)), at: start) == "Kedi · 1 kez")
        app.heard(.dogBark, at: start)
        #expect(app.pets.line(try #require(app.pets.last(source: .sound)), at: start) == "Köpek · 1 kez\nKedi: 5 dk önce")
    }

    // MARK: Wall check

    /// Until a check is passed at the spot where the phone stands, the first button of the day is the check.
    @Test func theCheckOfThisSpotCounts() {
        let app = app(), before = app.sensors.contact.place
        defer { app.sensors.contact.place = before }
        app.sensors.contact.place = nil
        app.tick()
        #expect(app.controls.check == nil)
        let good = WallCheck(place: "Salon", tapsFelt: 3, tapsHeard: 3, stepsFelt: 20, stepsHeard: 20, falseFelt: 0, falseHeard: 0, noise: 0.001, peak: 0.01)
        #expect(good.isPassed)
        app.openWallCheck()
        #expect(app.cover == .wallCheck)
        app.checks.add(good); app.sensors.contact.place = good.place
        app.wallCheckClosed()
        #expect(app.cover == nil && app.controls.check == good)
        // Moved to a spot that nobody has tested.
        app.sensors.contact.place = ""
        app.tick()
        #expect(app.controls.check == nil)
    }

    @Test func aPetThatKeepsStillIsSeen() {
        let app = app()
        app.received(Evidence(kind: .camera, time: now, motion: 0.5, confidence: 0.8, detail: .empty, subject: .cat))
        #expect(app.pets.last(subject: .cat, source: .camera) != nil)
        // The demo's cat never reaches the real journal, nor the real one the demo's.
        app.startDemo(at: 40)
        #expect(app.pets.moments.allSatisfy(\.simulated) && !app.pets.moments.isEmpty)
        app.stopDemo()
        #expect(app.pets.moments.count == 1)
    }

    // MARK: Log and navigation

    @Test func answersStayWithTheEntry() throws {
        let app = app()
        app.noteMissed(.pet)
        let missed = try #require(app.log.events.first)
        #expect(missed.label == .missed && missed.title == "Uygulama kaçırdı")
        app.setLabel(.falseAlarm, who: nil, for: .event(missed))
        #expect(app.log.events.first?.label == .falseAlarm)
        app.heard(.catMeow, at: .now)
        let meow = try #require(app.pets.moments.first)
        app.setLabel(.right, who: nil, for: .pet(meow))
        #expect(app.pets.moments.first?.label == .right)
        app.deleteDiary()
        #expect(app.log.events.isEmpty && app.pets.moments.isEmpty)
    }

    @Test func screensOpenInTheTabTheUserIsIn() {
        let app = app()
        app.show(.contact)
        #expect(app.tab == .live && app.livePath == [.contact])
        app.show(.contact)
        #expect(app.livePath == [.contact])
        app.tab = .diary
        app.show(.settings)
        #expect(app.tab == .tools && app.toolsPath == [.settings])
    }

    @Test func launchArguments() {
        let o = LaunchOptions(["app", "-demo", "-demoTime", "12", "-language", "en", "-screen", "settings"])
        #expect(o.demo && o.demoTime == 12 && o.language == .english && o.screen == "settings")
        #expect(LaunchOptions(["-language", "de"]).language == nil)
        for name in Route.allCases.map(\.rawValue) {
            let app = app("-screen", name)
            #expect(app.toolsPath.first?.rawValue == name)
        }
    }

    /// Every word that this app adds itself is there in both languages, and they differ where they should.
    @Test func everyNameHasTwoLanguages() {
        func both(_ say: () -> String) -> (String, String) { (AppLanguage.using(.turkish, say), AppLanguage.using(.english, say)) }
        for r in Route.allCases {
            let (tr, en) = both { r.when }
            #expect(!tr.isEmpty && !en.isEmpty && tr != en, "\(r)")
        }
        for p in Permission.allCases { let (tr, en) = both { p.use }; #expect(tr != en) }
        for t in AppTab.allCases { let (tr, en) = both { t.title }; #expect(tr != en) }
    }
}
