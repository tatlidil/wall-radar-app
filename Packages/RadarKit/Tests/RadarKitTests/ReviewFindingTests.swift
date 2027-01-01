import Testing
import Foundation
@testable import RadarKit

/// One test per confirmed review finding.
@Suite struct ReviewFindingTests {
    private func ev(_ k: SensorKind, _ t: Double, _ motion: Double, _ conf: Double, quiet: Double? = nil,
                    subject: Subject? = nil, measured: Bool = true, detail: Phrase = "") -> Evidence {
        Evidence(kind: k, time: t, motion: motion, confidence: conf, detail: detail, subject: subject,
                 motionMeasured: measured, quietConfidence: quiet)
    }

    // MARK: signal-2

    /// Fusion and guard together, two steps a second, as in the app.
    private func guarded(hints: Bool = false, until end: Double, handled: (Double) -> Bool = { _ in false },
                         excuse: ((Double, inout GuardMachine) -> Void)? = nil,
                         _ feed: (Double, inout FusionEngine) -> Void) -> (actions: [(t: Double, a: GuardMachine.Action)], machine: GuardMachine) {
        var c = GuardMachine.Config(); c.alertOnHint = hints
        var g = GuardMachine(config: c), f = FusionEngine(), out: [(t: Double, a: GuardMachine.Action)] = []
        g.start(uptime: 0)
        for t in stride(from: 0.0, to: end, by: 0.5) {
            feed(t, &f)
            excuse?(t, &g)
            for a in g.update(f.evaluate(at: t), uptime: t, phoneHandled: handled(t)) { out.append((t, a)) }
        }
        return (out, g)
    }

    /// The wall sensor drops out at 100 s, radio goes on with the strongest motion it can report.
    private func radioRemains(_ t: Double, _ f: inout FusionEngine) {
        f.setState(.contact, t < 100 ? .running : .paused("Telefon hareket ediyor."))
        f.setState(.radio, .running)
        if t < 100 { f.ingest(ev(.contact, t, 0.1, 0.9), at: t) }
        f.ingest(ev(.radio, t, t < 100 ? 0.1 : 1, 0.95), at: t)
    }

    @Test func guardSaysWhenTheRemainingSensorsCanNeverAlert() {
        let r = guarded(until: 280, radioRemains)
        #expect(r.actions.map(\.a) == [.armed, .cannotAlert])
        #expect(r.actions.last.map { abs($0.t - 120) <= 1 } == true)
        #expect(r.machine.blindness == .cannotAlert && r.machine.blindTotal > 170)
        // With the weak-hint switch on, radio alone can alert, so nothing is wrong.
        let h = guarded(hints: true, until: 280, radioRemains)
        #expect(!h.actions.contains { $0.a == .cannotAlert } && h.actions.contains { $0.a == .alert(certain: false) })
    }

    @Test func guardRecoversWhenTheStrongSensorReturns() {
        let r = guarded(until: 300) { t, f in
            let out = (100..<200).contains(t)
            f.setState(.contact, out ? .paused("x") : .running); f.setState(.radio, .running)
            if !out { f.ingest(ev(.contact, t, 0.1, 0.9), at: t) }
            f.ingest(ev(.radio, t, 0.1, 0.5), at: t)
        }
        #expect(r.actions.map(\.a) == [.armed, .cannotAlert, .sightRestored] && r.machine.blindness == nil)
    }

    @Test func fusionKnowsWhatItsSensorsCanReach() {
        func reach(_ list: [(SensorKind, Double)]) -> Bool {
            var f = FusionEngine()
            for i in 0..<8 { for (k, c) in list { f.ingest(ev(k, Double(i) / 2, 0.1, c), at: Double(i) / 2) } }
            return f.evaluate(at: 3.5).canReachMotion
        }
        #expect(reach([(.contact, 0.9)]) && reach([(.contact, 0.5), (.radio, 0.5)]))
        #expect(!reach([(.radio, 1)]) && !reach([(.contact, 0.5)]) && !reach([]))
        // 0.5 is how sure a camera is that nobody stands in its view, not how sure it would be about somebody who does.
        #expect(reach([(.camera, 0.5)]) && !reach([(.camera, 0.15)]))
    }

    // MARK: signal-3

    @Test func shakyWallShowsStepsButItsSilenceIsNoCalm() {
        func run(_ motion: Double) -> FusedReading {
            var f = FusionEngine(), r = FusedReading.none(at: 0)
            f.setState(.contact, .running)
            for i in 0..<60 {
                let t = Double(i) / 2
                f.ingest(ev(.contact, t, motion, 0.9, quiet: 0.3), at: t); r = f.evaluate(at: t)
            }
            return r
        }
        #expect(run(0.95).status == .motion)
        let quiet = run(0.1)
        #expect(quiet.status == .unsure && !quiet.hintsMotion && quiet.canReachMotion)
        #expect(quiet.sensors.first?.verdict == .unclear)
    }

    /// The very values the wall sensor sends while a washing machine runs.
    @Test func shakyWallIsNotListedAsQuietAndCanStillAlert() {
        func run(possible: Double?) -> FusedReading {
            var f = FusionEngine(), r = FusedReading.none(at: 0)
            f.setState(.contact, .running)
            for t in stride(from: 0.0, to: 20, by: 0.5) {
                f.ingest(Evidence(kind: .contact, time: t, motion: 0.2, confidence: 0.6, detail: "", quietConfidence: 0.5, possibleConfidence: possible), at: t)
                r = f.evaluate(at: t)
            }
            return r
        }
        #expect(run(possible: 1).status == .unsure && run(possible: 1).sensors.first?.verdict == .unclear)
        #expect(run(possible: 1).canReachMotion && !run(possible: nil).canReachMotion)
    }

    // MARK: signal-4

    private func camera(_ values: [Evidence], wall: Double, seconds: Double = 20) -> FusedReading {
        var f = FusionEngine(), r = FusedReading.none(at: 0)
        for t in stride(from: 0.0, to: seconds, by: 0.5) {
            f.ingest(ev(.contact, t, wall, 0.9), at: t)
            for v in values { var e = v; e.time = t; f.ingest(e, at: t) }
            r = f.evaluate(at: t)
        }
        return r
    }

    @Test func seenButUnmeasuredIsNeitherQuietNorMotion() {
        let lost = ev(.camera, 0, 0.5, 0.4, subject: .person, measured: false, detail: "İnsan görünüyor, yeri ölçülemedi")
        let r = camera([lost], wall: 0.1)
        #expect(r.status == .unsure && !r.hintsMotion && r.agreeing.isEmpty)
        #expect(r.sensors.first { $0.kind == .camera }?.verdict == .unmeasured("İnsan görünüyor, yeri ölçülemedi"))
        #expect(r.explanation == "İnsan görünüyor, yeri ölçülemedi. Hareket edip etmediği belli değil.")
        // Whatever number came with it means nothing.
        var loud = lost; loud.motion = 1
        #expect(camera([loud], wall: 0.1).hintsMotion == false && camera([loud], wall: 0.1).status == .unsure)
        // It does not hold back motion that another sensor measured.
        #expect(camera([lost], wall: 0.9).status == .motion && camera([lost], wall: 0.9).agreeing == [.contact])
    }

    @Test func oneUnmeasuredSubjectBesideAMeasuredOne() {
        let lost = ev(.camera, 0, 0.5, 0.4, subject: .person, measured: false, detail: "İnsan görünüyor")
        for still in [[ev(.camera, 0, 0.5, 0.9, subject: .cat), lost], [lost, ev(.camera, 0, 0.5, 0.9, subject: .cat)]] {
            #expect(camera(still, wall: 0.1).status == .unsure)
        }
        let r = camera([lost, ev(.camera, 0, 0.9, 0.9, subject: .cat)], wall: 0.1)
        #expect(r.status == .motion && r.agreeing == [.camera])
    }

    @Test func unmeasuredAloneCannotAlertAndEndsWithItsData() {
        var f = FusionEngine()
        for i in 0..<20 { f.ingest(ev(.camera, Double(i) / 2, 0.5, 0.4, subject: .cat, measured: false, detail: "Kedi görünüyor"), at: Double(i) / 2) }
        let r = f.evaluate(at: 9.5)
        #expect(r.status == .unsure && !r.canReachMotion)
        #expect(f.evaluate(at: 20).status == .noReading && f.evaluate(at: 20).sensors.first?.verdict == .stale)
        // Placed again and standing still: calm returns.
        for i in 0..<20 { f.ingest(ev(.camera, 20 + Double(i) / 2, 0.5, 0.9, subject: .cat), at: 20 + Double(i) / 2); _ = f.evaluate(at: 20 + Double(i) / 2) }
        #expect(f.evaluate(at: 29.5).status == .calm)
    }

    // MARK: signal-6

    @Test func onlyRealMovementTintsARoom() {
        #expect(!ev(.camera, 0, 0.5, 0.9, subject: .cat).showsMotion)
        #expect(!ev(.camera, 0, 0.52, 0.9, subject: .cat).showsMotion)
        #expect(ev(.camera, 0, 0.55, 0.9, subject: .cat).showsMotion)
        #expect(!ev(.camera, 0, 0.9, 0.9, subject: .cat, measured: false).showsMotion)
        #expect(ev(.radio, 0, 0.5, 0.5).showsMotion && !ev(.radio, 0, 0.49, 0.5).showsMotion)
        #expect(!ev(.xray, 0, 1, 1).showsMotion)
    }

    @Test func slowlyWalkingCatIsNotCalledStill() {
        // 0.1 m/s, the slowest walk the camera node tells apart from jitter.
        let r = camera([ev(.camera, 0, 0.55, 0.85, subject: .cat)], wall: 0.1)
        #expect(r.status == .motion && r.agreeing == [.camera])
        #expect(camera([ev(.camera, 0, 0.5, 0.85, subject: .cat)], wall: 0.1).status == .calm)
    }

    // MARK: ios-2

    private func wall(_ t: Double, _ f: inout FusionEngine) {
        f.setState(.contact, (150..<158).contains(t) ? .paused("Telefon hareket ediyor.") : .running)
        if !(150..<158).contains(t) { f.ingest(ev(.contact, t, 0.1, 0.9), at: t) }
    }

    @Test func movedPhoneAlertsWithinTwoSeconds() {
        let r = guarded(until: 300, handled: { (150..<158).contains($0) }, wall)
        #expect(r.actions.map(\.a) == [.armed, .phoneMoved])
        #expect(r.actions.last.map { $0.t >= 151 && $0.t <= 152 } == true)
        #expect({ if case .alarm = r.machine.phase { true } else { false } }())
    }

    @Test func handlingAlertsOncePerPickUpAndNotWhileLeavingOrAfterAcknowledging() {
        // Held from the start: nothing during the exit delay, and arming waits for the phone to be put down.
        let leaving = guarded(until: 140, handled: { $0 < 80 }) { t, f in f.ingest(self.ev(.contact, t, 0.1, 0.9), at: t) }
        #expect(leaving.actions.map(\.a) == [.armed] && leaving.actions[0].t >= 85)
        let nudge = guarded(until: 140, handled: { $0 == 100 }) { t, f in f.ingest(self.ev(.contact, t, 0.1, 0.9), at: t) }
        #expect(nudge.actions.map(\.a) == [.armed])

        var g = GuardMachine(); g.start(uptime: 0)
        var calm = FusedReading.none(at: 0); calm.status = .calm
        var moved: [Double] = []
        for t in stride(from: 0.0, to: 400, by: 0.5) {
            if t == 104 { g.acknowledge(uptime: t) }
            for a in g.update(calm, uptime: t, phoneHandled: t >= 100) where a == .phoneMoved { moved.append(t) }
        }
        #expect(moved.first == 101 && moved.dropFirst().allSatisfy { $0 >= 224 } && moved.count <= 3)
    }

    // MARK: ios-5

    @Test func ownSirenIsNotReportedAsBlindness() {
        func run(excused: Bool) -> [GuardMachine.Action] {
            guarded(until: 300, excuse: { t, g in if excused, (102.5..<132.5).contains(t) { g.expectBlindness(untilUptime: t + 15) } }) { t, f in
                f.setState(.contact, t < 102.5 ? .running : t < 132.5 ? .idle : t < 139.5 ? .calibrating(0.5) : .running)
                if t < 102.5 || t >= 139.5 { f.ingest(self.ev(.contact, t, (100..<102.5).contains(t) ? 0.95 : 0.1, 0.9), at: t) }
            }.actions.map(\.a)
        }
        #expect(run(excused: false) == [.armed, .alert(certain: true), .blind, .sightRestored])
        #expect(run(excused: true) == [.armed, .alert(certain: true)])
    }

    @Test func realLossAfterTheSirenIsStillReported() {
        let r = guarded(until: 300, excuse: { t, g in if (102.5..<132.5).contains(t) { g.expectBlindness(untilUptime: t + 15) } }) { t, f in
            f.setState(.contact, t < 102.5 ? .running : .idle)
            if t < 102.5 { f.ingest(self.ev(.contact, t, (100..<102.5).contains(t) ? 0.95 : 0.1, 0.9), at: t) }
        }
        #expect(r.actions.map(\.a) == [.armed, .alert(certain: true), .blind])
        #expect(r.actions.last.map { $0.t < 170 } == true)
        // Not measured is not measured: the siren's own time is in the total.
        #expect(r.machine.blindTotal > 190)
    }
}

/// ios-1: guard mode must leave a trace even when the app never gets to say goodbye.
@MainActor @Suite struct GuardJournalTests {
    @Test func crashIsReportedOnTheNextLaunch() {
        let d = TestDefaults()
        let j = GuardJournal(defaults: d)
        j.begin(at: 1000)
        for t in stride(from: 1000.5, through: 2260, by: 0.5) { j.beat(at: t, armedSince: t >= 1065 ? 1065 : nil, blind: t > 2000 ? 40 : 0) }
        // No goodbye. A new process reads what is on disk.
        let next = GuardJournal(defaults: d)
        #expect(next.interruption == nil)
        var log: [HomeEvent] = []
        next.recover { log.append($0) }
        #expect(next.interruption?.cause == .died && abs((next.interruption?.at ?? 0) - 2260) <= 10)
        #expect(log.count == 1 && log[0].start == 1065 && abs(log[0].end - 2260) <= 10)
        #expect(log[0].note == .guardRun(GuardRun(end: .died, blind: 40)))
        // The note stays over further launches until the user has seen it; the row is written once.
        let third = GuardJournal(defaults: d)
        third.recover { log.append($0) }
        #expect(log.count == 1 && third.interruption?.cause == .died)
        third.dismiss()
        #expect(GuardJournal(defaults: d).interruption == nil)
    }

    @Test func crashDuringTheExitDelayIsReportedButClaimsNoGuarding() {
        let d = TestDefaults()
        GuardJournal(defaults: d).begin(at: 1000)
        let next = GuardJournal(defaults: d)
        next.recover { _ in Issue.record("nothing was guarded yet") }
        #expect(next.interruption == GuardInterruption(at: 1000, cause: .died))
    }

    @Test func leavingTheAppSurvivesALaterKill() {
        let d = TestDefaults()
        let j = GuardJournal(defaults: d)
        j.begin(at: 0); j.beat(at: 70, armedSince: 65, blind: 0)
        let e = j.end(at: 500, .leftApp)
        #expect(e?.start == 65 && e?.end == 500 && e?.note == .guardRun(GuardRun(end: .leftApp, blind: 0)))
        let next = GuardJournal(defaults: d)
        next.recover { _ in Issue.record("already logged") }
        #expect(next.interruption == GuardInterruption(at: 500, cause: .leftApp))
        next.begin(at: 600)
        #expect(next.interruption == nil)
    }

    @Test func userStopLeavesARowButNoWarning() {
        let d = TestDefaults()
        let j = GuardJournal(defaults: d)
        j.begin(at: 0); j.beat(at: 100, armedSince: 65, blind: 12)
        #expect(j.end(at: 130, .user)?.note == .guardRun(GuardRun(end: .user, blind: 12)))
        let next = GuardJournal(defaults: d)
        next.recover { _ in Issue.record("nothing was open") }
        #expect(next.interruption == nil)
        // Stopped before the exit delay was over: nothing was guarded, so nothing is claimed.
        j.begin(at: 200)
        #expect(j.end(at: 220, .user) == nil && j.end(at: 221, .user) == nil)
    }

    @Test func rowSaysWhatWasNotMeasured() {
        #expect(GuardRun(end: .user, blind: 0).remarks == [])
        #expect(GuardRun(end: .died, blind: 2400).remarks == ["40 dk yeterli ölçüm yoktu", "yarıda kesildi"])
        #expect(GuardRun(end: .leftApp, blind: 5).remarks == ["uygulama ekrandan kalkınca durdu"])
    }

    @Test func oldLogFilesStillOpen() throws {
        let old = #"[{"id":"6B29FC40-CA47-1067-B31D-00DD010662DA","start":1,"end":2,"sensors":["contact"],"subjects":[],"certain":true,"duringGuard":false}]"#
        let e = try JSONDecoder().decode([HomeEvent].self, from: Data(old.utf8))
        #expect(e.count == 1 && e[0].note == nil)
        let new = HomeEvent(start: 1, end: 9, sensors: [], certain: true, duringGuard: true, note: .guardRun(GuardRun(end: .died, blind: 3)))
        #expect(try JSONDecoder().decode(HomeEvent.self, from: JSONEncoder().encode(new)) == new)
    }
}
