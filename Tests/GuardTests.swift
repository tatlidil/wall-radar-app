import Combine
import Foundation
import Testing
import UIKit
import RadarKit
@testable import WallRadar

@MainActor private final class FakeWall: GuardSenses {
    var wallState = SensorState.idle, isWallOn = false, isWallDelivering = false
    var wallProblem: Phrase?, wallNeedsPermission = false
    var isPhoneHandled = false, isMicrophoneLive = false, isMicrophoneDenied = false
    var isRadioOn = false, hasRadioDevices = false, isBluetoothDenied = false, isBluetoothAsking = false
    /// What `startWall` leads to.
    var delivers = true, hears = true
    var relearned = 0
    let calls = PassthroughSubject<RadarKit.Subject, Never>()
    var petCalls: AnyPublisher<RadarKit.Subject, Never> { calls.eraseToAnyPublisher() }
    func startWall() { isWallOn = true; isWallDelivering = delivers; isMicrophoneLive = hears; wallState = .running }
    func stopWall() { isWallOn = false; isWallDelivering = false; isMicrophoneLive = false; wallState = .idle }
    func relearnWall() { relearned += 1 }
    func startRadio() { isRadioOn = true }
    func stopRadio() { isRadioOn = false }
}

@MainActor private final class FakeOutlet: GuardOutlet {
    var uptime: TimeInterval = 1000
    var isAppActive = true
    var mayListen = true
    var asked: [String] = [], posts: [(id: String, title: String, sound: Bool, after: TimeInterval?)] = [], withdrawn: [String] = []
    var systemSounds = false, holds = false
    var siren: ((Bool) -> Void)?
    var alerts: [String] { posts.filter { $0.after == nil }.map(\.title) }
    func askMicrophone() async -> Bool { asked.append("microphone"); return mayListen }
    func askNotifications() async -> Bool { asked.append("notifications"); return true }
    func areNotificationsAllowed() async -> Bool? { true }
    func post(id: String, title: String, body: String, sound: Bool, after: TimeInterval?) { posts.append((id, title, sound, after)) }
    func withdraw(id: String) { withdrawn.append(id) }
    func allowSystemSounds(_ on: Bool) { systemSounds = on }
    func playSiren(seconds: Int, ended: @escaping @MainActor (Bool) -> Void) { siren = ended }
    func stopSiren() { let s = siren; siren = nil; s?(true) }
    func holdOn(_ on: Bool) { holds = on }
}

/// Guard mode with a made-up wall, phone and clock. Nothing asks, measures or rings.
@MainActor private final class Rig {
    let wall = FakeWall(), phone = FakeOutlet(), guardian: GuardController
    var rows: [HomeEvent] = [], canSave: Phrase?, finished: Bool?
    var calendar: TimeInterval = 700_000_000
    private var isDemo = false

    init(demo: Bool = false) {
        guardian = GuardController(outlet: phone, journal: GuardJournal(defaults: Fresh()), patience: 0.5)
        guardian.exitDelay = 30; guardian.loud = false; guardian.hints = false; guardian.pets = false
        isDemo = demo
        guardian.connect(sensors: wall, isDemo: { [weak self] in self?.isDemo ?? false }, changed: {},
                         record: { [weak self] e in self?.rows.append(e) }, checkCanSave: { [weak self] in self?.canSave },
                         finished: { [weak self] in self?.finished = $0 })
    }
    /// `seconds` of the same reading, two a second.
    func run(_ seconds: TimeInterval, _ status: HomeStatus = .calm) {
        for _ in 0..<Int(seconds * 2) { phone.uptime += 0.5; calendar += 0.5; look(status) }
    }
    func look(_ status: HomeStatus = .calm) {
        var r = FusedReading.none(at: calendar)
        r.status = status
        guardian.update(r, at: calendar, place: nil)
    }
    func start() async { guardian.start(); await prepared() }
    func prepared() async {
        for _ in 0..<200 where guardian.preparation != nil { try? await Task.sleep(for: .seconds(0.02)) }
    }
    func startArmed() async {
        await start()
        run(40)
        #expect(guardian.phase != .off && guardian.isListening)
    }
    var gaps: [HomeEvent] { rows.filter { $0.note == .gap } }
    var runs: [GuardRun] { rows.compactMap { if case .guardRun(let r) = $0.note { r } else { nil } } }
}

/// Settings that live as long as the test.
private final class Fresh: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: nil)! }
    override func data(forKey k: String) -> Data? { values[k] as? Data }
    override func set(_ v: Any?, forKey k: String) { values[k] = v }
    override func removeObject(forKey k: String) { values[k] = nil }
}

@MainActor @Suite(.serialized) struct GuardTests {
    // MARK: Before the countdown (walk-1, walk-2)

    @Test func countdownWaitsForAnswersAndData() async throws {
        let rig = Rig()
        rig.wall.delivers = false
        rig.guardian.start()
        try await Task.sleep(for: .seconds(0.1))
        #expect(rig.phone.asked == ["notifications", "microphone"])
        #expect(rig.guardian.preparation == .sensors && !rig.guardian.isOn)
        rig.wall.isWallDelivering = true
        await rig.prepared()
        #expect(rig.guardian.isOn && rig.guardian.canLock)
    }

    @Test func timeDoesNotRunWhileAQuestionIsOpen() async throws {
        let rig = Rig()
        rig.wall.hasRadioDevices = true; rig.wall.isBluetoothAsking = true; rig.phone.isAppActive = false
        rig.guardian.start()
        try await Task.sleep(for: .seconds(1.2))
        #expect(rig.guardian.preparation == .sensors)
        rig.wall.isBluetoothAsking = false
        await rig.prepared()
        #expect(rig.guardian.isOn && rig.wall.isRadioOn)
    }

    @Test func doesNotStartWithoutData() async {
        let rig = Rig()
        rig.wall.delivers = false
        await rig.start()
        #expect(!rig.guardian.isOn && rig.guardian.failure != nil)
        #expect(!rig.wall.isWallOn && rig.rows.isEmpty)
    }

    @Test func missingPermissionIsNamedAndRadioMayGoAlone() async {
        let rig = Rig()
        rig.wall.delivers = false; rig.wall.hasRadioDevices = true
        rig.wall.wallProblem = Phrase("Hareket izni kapalı.", "Motion access is off.")
        await rig.start()
        #expect(rig.guardian.failure == rig.wall.wallProblem && !rig.guardian.isOn)
        rig.phone.asked = []; rig.guardian.loud = true; rig.guardian.hints = true
        rig.guardian.start(withoutWall: true)
        await rig.prepared()
        #expect(rig.guardian.isOn && rig.wall.isRadioOn && !rig.wall.isWallOn && !rig.guardian.canLock)
        rig.run(200)
        rig.run(3, .motion)
        #expect(rig.guardian.isSounding)
        rig.phone.siren?(true)
        rig.run(100, .noReading)
        #expect(rig.wall.relearned == 0 && !rig.phone.asked.contains("microphone"), "radio only never opens the microphone")
    }

    @Test func deniedMicrophoneDoesNotHoldItUpButForbidsLocking() async {
        let rig = Rig()
        rig.phone.mayListen = false; rig.wall.hears = false
        await rig.start()
        #expect(rig.guardian.isOn && !rig.guardian.canLock)
    }

    @Test func callingItOffStopsOnlyWhatItStarted() async throws {
        for wasMeasuring in [true, false] {
            let rig = Rig()
            rig.wall.delivers = false
            if wasMeasuring { rig.wall.startWall() }
            rig.guardian.start()
            try await Task.sleep(for: .seconds(0.05))
            rig.guardian.cancelPreparation()
            #expect(rig.wall.isWallOn == wasMeasuring && !rig.guardian.isOn && rig.guardian.preparation == nil)
        }
    }

    @Test func aFullPhoneIsToldButDoesNotStopIt() async {
        let rig = Rig()
        rig.canSave = Phrase("Telefonda yer yok.", "The phone is full.")
        await rig.start()
        #expect(rig.guardian.isOn && rig.guardian.logProblem == rig.canSave)
    }

    @Test func neverListensWithoutAReading() async {
        let rig = Rig()
        await rig.start()
        rig.run(35, .noReading)
        #expect(rig.guardian.blindness == .noReading && !rig.guardian.isListening)
        rig.run(200, .noReading)
        #expect(!rig.guardian.isWatching)
        #expect(rig.phone.alerts.count == 1)
        rig.guardian.stop()
        #expect(rig.runs.last?.neverArmed == true)
    }

    // MARK: Locked (device-8)

    @Test func goesOnWhenLockedAndComesBack() async {
        let rig = Rig()
        rig.wall.hasRadioDevices = true
        await rig.startArmed()
        #expect(rig.guardian.appLeft())
        #expect(rig.wall.isWallOn && !rig.wall.isRadioOn)
        rig.run(60)
        rig.run(3, .motion)
        #expect(rig.guardian.alertCount == 1 && rig.phone.alerts.count == 1)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        #expect(rig.wall.isRadioOn)
        rig.guardian.finish()
        #expect(rig.finished == true && rig.gaps.isEmpty && rig.guardian.interruption == nil)
    }

    @Test func endsWhenLockedWithoutMicrophone() async {
        let rig = Rig()
        rig.wall.hears = false; rig.phone.mayListen = false
        await rig.startArmed()
        #expect(!rig.guardian.appLeft())
        #expect(!rig.guardian.isOn && rig.guardian.interruption?.cause == .leftApp)
        #expect(rig.phone.alerts.count == 1)
    }

    @Test func samplesThatStopBehindTheLockAreLogged() async throws {
        let rig = Rig()
        await rig.startArmed()
        rig.guardian.appLeft()
        let from = rig.calendar
        rig.run(120, .noReading)
        #expect(!rig.guardian.isListening && rig.guardian.isBlind)
        #expect(rig.phone.alerts == [L("Ölçüm yok", "No reading")])
        rig.run(5)
        let gap = try #require(rig.guardian.gaps.first), row = try #require(rig.rows.first)
        #expect(rig.guardian.gaps.count == 1 && rig.guardian.isListening)
        #expect(abs(gap.start - from) <= 1 && abs(gap.length - 120) <= 1)
        #expect(row.id == gap.id && row.start == gap.start && row.end == gap.end && row.duringGuard)
        rig.guardian.finish()
        #expect(rig.gaps.count == 1 && rig.runs.count == 1 && abs(rig.runs[0].blind - 120) <= 1)
    }

    @Test func timeInWhichIOSHadStoppedTheAppIsLogged() async throws {
        let rig = Rig()
        await rig.startArmed()
        rig.guardian.appLeft()
        rig.phone.uptime += 600; rig.calendar += 600
        rig.look()
        #expect(abs(try #require(rig.guardian.gaps.first).length - 600) <= 1)
        // The message that says so was waiting in iOS all along.
        let sign = try #require(rig.phone.posts.last { $0.id == GuardController.signID })
        #expect((61...600).contains(sign.after ?? 0))
        rig.guardian.stop()
        #expect(rig.phone.withdrawn.last == GuardController.signID)
    }

    @Test func anOpenGapIsLoggedAtTheEnd() async {
        let rig = Rig()
        await rig.startArmed()
        rig.run(30, .noReading)
        rig.guardian.stop()
        #expect(rig.gaps.count == 1 && rig.gaps[0].duration >= 29 && rig.runs.count == 1)
    }

    @Test func asksForTimeWhileTheMicrophoneIsClosed() async {
        let rig = Rig()
        await rig.startArmed()
        rig.guardian.appLeft()
        rig.wall.isMicrophoneLive = false
        rig.run(1)
        #expect(rig.phone.holds && !rig.guardian.canLock)
        rig.wall.isMicrophoneLive = true
        rig.run(1)
        #expect(!rig.phone.holds)
    }

    /// recovery-4
    @Test func triesAWallSensorThatGaveUpAgain() async {
        let rig = Rig()
        await rig.startArmed()
        let before = rig.wall.relearned
        rig.wall.wallState = .unavailable(.empty)
        rig.run(200, .noReading)
        #expect((4...5).contains(rig.wall.relearned - before))
    }

    // MARK: Sound (device-5, device-11)

    @Test func theSirenKeepsTheMicrophoneAndIsNotTakenForMovement() async {
        let rig = Rig()
        rig.guardian.loud = true
        await rig.startArmed()
        let before = rig.wall.relearned
        rig.run(3, .motion)
        #expect(rig.guardian.isSounding && rig.wall.isWallOn && rig.guardian.ignores(.contact) && !rig.guardian.ignores(.radio))
        #expect(!rig.phone.systemSounds, "a silent message needs no system sound")
        #expect(rig.guardian.appLeft(), "locking the phone during the siren ends nothing")
        rig.run(29, .noReading)
        rig.phone.siren?(true)
        #expect(!rig.guardian.isSounding && rig.wall.relearned == before + 1)
        rig.run(10, .noReading)
        #expect(!rig.guardian.isBlind && rig.guardian.gaps.isEmpty)
        rig.run(3)
        rig.guardian.stop()
        #expect(rig.runs[0].blind > 30, "the total does count it")
    }

    @Test func aSirenThatCannotPlayBecomesAMessageWithSound() async {
        let rig = Rig()
        rig.guardian.loud = true
        await rig.startArmed()
        rig.run(3, .motion)
        rig.phone.siren?(false)
        #expect(rig.phone.posts.last?.sound == true && !rig.guardian.isSounding)
    }

    @Test func seenStopsTheSiren() async {
        let rig = Rig()
        rig.guardian.loud = true
        await rig.startArmed()
        rig.run(3, .motion)
        rig.guardian.acknowledge()
        #expect(!rig.guardian.isSounding && rig.guardian.isWatching && rig.phone.siren == nil)
    }

    @Test func systemSoundsAreAllowedForTheOwnMessageOnly() async throws {
        let rig = Rig()
        await rig.startArmed()
        rig.run(3, .motion)
        #expect(rig.phone.systemSounds)
        try await Task.sleep(for: .seconds(4.6))
        #expect(!rig.phone.systemSounds)
    }

    // MARK: Pets

    @Test func tellsAboutAPetThatKeepsCalling() async throws {
        let rig = Rig()
        rig.guardian.pets = true; rig.guardian.loud = true
        await rig.startArmed()
        for _ in 0..<3 { rig.wall.calls.send(.dog); try await Task.sleep(for: .seconds(0.05)); rig.run(5) }
        #expect(rig.guardian.lastPetCall?.subject == .dog && rig.phone.alerts.count == 1)
        #expect(!rig.guardian.isSounding && rig.guardian.alertCount == 0)
    }

    @Test func petCallsHaveALimit() {
        var c = PetCalls()
        var told: [TimeInterval] = []
        for t in stride(from: 0.0, to: 1500, by: 5) where c.hear(.dog, uptime: t) { told.append(t) }
        #expect(told == [10, 610, 1210])
        var howl = PetCalls()
        let long = stride(from: 0.0, to: 8, by: 0.5).map { howl.hear(.dog, uptime: $0) }
        #expect(!long.contains(true), "one long howl is one call")
        var d = PetCalls()
        let one = stride(from: 0.0, to: 1.9, by: 0.4).map { d.hear(.cat, uptime: $0) }
        #expect(!one.contains(true), "results for one and the same meow")
        #expect(!d.hear(.dog, uptime: 3) && !d.hear(.cat, uptime: 4) && d.hear(.cat, uptime: 8))
    }

    // MARK: Clock (recovery-12)

    @Test func aClockSetBackChangesNoLength() {
        var f = GapFinder()
        #expect(f.update(now: 5000, uptime: 100, counts: true, isListening: true, longestPause: 5) == nil)
        #expect(f.update(now: 5000.5, uptime: 100.5, counts: true, isListening: false, longestPause: 5) == nil)
        let gap = f.update(now: 1430, uptime: 130, counts: true, isListening: true, longestPause: 5)
        #expect(gap?.length == 29.5 && gap?.start == 5000.5 && gap?.end == 5000.5)
        #expect(f.finish(now: 1431, uptime: 131) == nil)
    }

    @Test func alertsGoOnAfterTheClockWasSetBack() async {
        let rig = Rig()
        await rig.startArmed()
        rig.run(3, .motion)
        rig.calendar -= 3600
        rig.run(130)
        rig.run(3, .motion)
        #expect(rig.guardian.alertCount == 2)
    }

    // MARK: Words

    @Test func setupSaysWhatIsMissing() {
        var r = GuardReadiness()
        r.isWallTested = true; r.loud = true
        #expect(r.notes.map(\.weight) == [.tells] && !r.isBlocked)
        r.wallProblem = Phrase("a", "b"); r.isMicrophoneDenied = true; r.onCharger = false; r.areNotificationsAllowed = false
        r.volume = 0.3; r.logProblem = Phrase("c", "d")
        #expect(r.isBlocked && r.notes.first?.weight == .blocks && r.notes.count == 7)
        r.hints = true; r.hasRadioDevices = true
        #expect(!r.isBlocked)
        r.isBluetoothDenied = true; r.isWallTested = nil; r.wallProblem = nil
        #expect(r.notes.count == 8 && Set(r.notes.map(\.id)).count == 8)
        for n in r.notes { #expect(!n.text.turkish.isEmpty && !n.text.english.isEmpty && (n.text == r.logProblem || n.text.turkish != n.text.english)) }
    }

    @Test func demoAsksNothingAndTellsNobody() {
        let rig = Rig(demo: true)
        rig.guardian.start()
        rig.run(40); rig.run(3, .motion)
        #expect(rig.guardian.alertCount == 1 && rig.phone.posts.isEmpty && rig.phone.asked.isEmpty && rig.rows.isEmpty && !rig.wall.isWallOn)
    }

    @Test func iOSLetsItListenBehindTheLock() throws {
        #expect((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]) == ["audio"])
        func keys(_ language: String) throws -> Set<String> {
            let url = try #require(Bundle.main.url(forResource: "InfoPlist", withExtension: "strings", subdirectory: nil, localization: language))
            let texts = try #require(NSDictionary(contentsOf: url) as? [String: String])
            #expect(texts.values.allSatisfy { !$0.isEmpty })
            return Set(texts.keys)
        }
        #expect(try keys("tr") == keys("en"))
        for key in try keys("en") { #expect(Bundle.main.object(forInfoDictionaryKey: key) != nil) }
    }
}
