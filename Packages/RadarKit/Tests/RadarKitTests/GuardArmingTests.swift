import Testing
import Foundation
@testable import RadarKit

/// walk-1, recovery-4, recovery-12, device-4: guard mode claims to listen only when it can, and is certain only about movement.
@Suite struct GuardArmingTests {
    private typealias Row = (t: Double, a: GuardMachine.Action)

    private func run(until end: Double, hints: Bool = false, _ feed: (Double, inout FusionEngine) -> Void,
                     each: (Double, GuardMachine) -> Void = { _, _ in }) -> (actions: [Row], machine: GuardMachine) {
        var c = GuardMachine.Config(); c.alertOnHint = hints
        var g = GuardMachine(config: c), f = FusionEngine(), out: [Row] = []
        g.start(uptime: 0)
        for t in stride(from: 0.0, to: end, by: 0.5) {
            feed(t, &f)
            for a in g.update(f.evaluate(at: t), uptime: t) { out.append((t, a)) }
            each(t, g)
        }
        return (out, g)
    }
    private func wall(_ t: Double, _ motion: Double, lone: Bool = false) -> Evidence {
        Evidence(kind: .contact, time: t, motion: motion, confidence: 0.9, detail: "", isLone: lone)
    }

    // MARK: walk-1, recovery-4

    @Test func deadSensorsNeverArmAndAreReportedAsSoonAsTheUserIsGone() {
        var claimed = false
        let r = run(until: 600) { _, f in
            f.setState(.contact, .unavailable("Hareket izni kapalı")); f.setState(.radio, .unavailable("Bluetooth izni kapalı"))
        } each: { t, g in
            if g.isListening || g.isWatching { claimed = true }
            // Known on the screen while the user is still there.
            if t == 25 { #expect(g.blindness == .noReading && g.isLeaving) }
        }
        #expect(r.actions.map(\.a) == [.blind] && r.actions[0].t <= 61 && !claimed)
        #expect(r.machine.blindness == .noReading && abs(r.machine.blindTotal - 540) < 1)
    }

    @Test func sensorThatDiesWhileSettlingDoesNotArm() {
        let r = run(until: 300) { t, f in
            // Noise keeps it from settling, then Core Motion fails.
            f.setState(.contact, t < 80 ? .running : .unavailable("x"))
            if t < 80 { f.ingest(self.wall(t, 0.9), at: t) }
        }
        #expect(r.actions.map(\.a) == [.blind] && abs(r.actions[0].t - 100) < 6)
    }

    @Test func sensorsThatCannotAlertDoNotArmEither() {
        let r = run(until: 200) { t, f in
            f.setState(.radio, .running)
            f.ingest(Evidence(kind: .radio, time: t, motion: 0.1, confidence: 0.5, detail: ""), at: t)
        }
        #expect(r.actions.map(\.a) == [.cannotAlert] && !r.machine.isWatching)
    }

    @Test func armsAfterTheSensorComesBack() {
        let r = run(until: 300) { t, f in
            f.setState(.contact, t < 150 ? .unavailable("x") : t < 158 ? .calibrating((t - 150) / 8) : .running)
            if t >= 158 { f.ingest(self.wall(t, 0.1), at: t) }
        }
        #expect(r.actions.map(\.a) == [.blind, .sightRestored, .armed])
        #expect(r.actions[2].t >= 163 && r.machine.isListening)
        // The first minute and a half is a gap of this run, not a quiet home.
        #expect(abs(r.machine.blindTotal - 98) < 2)
    }

    @Test func learningTheQuietLevelIsNoFailureButNotForever() {
        func learning(_ seconds: Double) -> [Row] {
            run(until: 300) { t, f in
                f.setState(.contact, t < 60 + seconds ? .calibrating(min(0.99, t / 80)) : .running)
                if t >= 60 + seconds { f.ingest(self.wall(t, 0.1), at: t) }
            }.actions
        }
        #expect(learning(28).map(\.a) == [.armed])
        #expect(learning(240).map(\.a) == [.blind])
        // Radio learning on beside a dead wall sensor promises nothing.
        let radio = run(until: 200) { t, f in f.setState(.contact, .unavailable("x")); f.setState(.radio, .calibrating(0.99)) }
        #expect(radio.actions.map(\.a) == [.blind] && radio.actions[0].t <= 61)
    }

    @Test func aSensorThatStartsOverAgainAndAgainIsReported() {
        let r = run(until: 400) { t, f in f.setState(.contact, t.truncatingRemainder(dividingBy: 10) < 2 ? .calibrating(0) : .paused("Sensörden veri gelmiyor.")) }
        #expect(r.actions.map(\.a) == [.blind] && r.actions[0].t < 180)
    }

    @Test func listeningIsNotClaimedInTheFirstBlindSecondsEither() {
        let r = run(until: 125) { t, f in
            f.setState(.contact, t < 110 ? .running : .paused("x"))
            if t < 110 { f.ingest(self.wall(t, 0.1), at: t) }
        } each: { t, g in
            if (70..<110).contains(t) { #expect(g.isListening) }
            if t >= 110.5 { #expect(!g.isListening && g.isWatching && !g.isBlind) }
        }
        #expect(r.actions.map(\.a) == [.armed])
    }

    // MARK: device-4

    private func knock(_ t: Double, at: [Double], lone: Bool) -> Evidence {
        // What the wall sensor sends: up at once, held for 2.5 s.
        let on = at.contains { (0..<2.5).contains(t - $0) }
        return wall(t, on ? 0.9 : 0.1, lone: on && lone)
    }

    @Test func aLoneThumpIsNeverCertain() {
        let thumps = [100.0, 130, 170, 230]
        for hints in [false, true] {
            let r = run(until: 300, hints: hints) { t, f in f.ingest(self.knock(t, at: thumps, lone: true), at: t) }
            #expect(!r.actions.contains { $0.a == .alert(certain: true) })
        }
        // The same thumps without the mark raise the alarm: the mark is what makes the difference.
        #expect(run(until: 300) { t, f in f.ingest(self.knock(t, at: thumps, lone: false), at: t) }.actions.contains { $0.a == .alert(certain: true) })
        var f = FusionEngine(), seen: Set<HomeStatus> = [], said: Set<String> = []
        for t in stride(from: 0.0, to: 30, by: 0.2) {
            f.ingest(knock(t, at: [15], lone: true), at: t)
            let r = f.evaluate(at: t); seen.insert(r.status)
            if r.hintsMotion { said.insert(r.explanation) }
        }
        #expect(seen == [.unsure, .calm] && said == ["Tek bir vuruş. Devamı gelmezse hareket sayılmaz."])
    }

    @Test func aWalkThatBeginsWithOneBeatIsCertain() {
        let r = run(until: 200) { t, f in
            let walking = (100..<110).contains(t)
            f.ingest(self.wall(t, walking ? 0.9 : 0.1, lone: walking && t < 101), at: t)
        }
        #expect(r.actions.map(\.a) == [.armed, .alert(certain: true)] && r.actions[1].t < 105)
    }

    @Test func maybeDoesNotSwallowTheCertainAlertAfterIt() {
        var c = GuardMachine.Config(); c.alertOnHint = true
        var g = GuardMachine(config: c), out: [Row] = []
        g.start(uptime: 0)
        for t in 0..<200 {
            var r = FusedReading.none(at: 0)
            r.status = t < 100 ? .calm : t < 110 ? .unsure : .motion; r.hintsMotion = (100..<110).contains(t)
            out += g.update(r, uptime: Double(t)).map { (Double(t), $0) }
        }
        #expect(out.map(\.a) == [.armed, .alert(certain: false), .alert(certain: true)] && out[2].t == 111)
    }

    // MARK: recovery-12

    @Test func uptimeOnlyGoesForward() {
        var last = Uptime.now
        for _ in 0..<1000 { let n = Uptime.now; #expect(n >= last); last = n }
        // Counts sleep, so it is never behind the clock that does not.
        #expect(last >= ProcessInfo.processInfo.systemUptime - 1)
    }

    @Test func theCalendarInsideTheReadingDoesNotMatter() {
        // Intruder every 5 minutes; the phone's clock is set back an hour in between.
        var f = FusionEngine(), g = GuardMachine(), alerts = 0
        g.start(uptime: 0)
        for up in stride(from: 0.0, to: 6000, by: 0.5) {
            let calendar = 1_000_000 + up - (up > 2000 ? 3600 : 0), moves = up > 300 && up.truncatingRemainder(dividingBy: 300) < 5
            f.ingest(wall(calendar, moves ? 0.9 : 0.1), at: calendar)
            alerts += g.update(f.evaluate(at: calendar), uptime: up).filter { $0 == .alert(certain: true) }.count
        }
        #expect(alerts == 19)
    }

    @Test func timeInWhichTheAppWasStoppedCountsAsAGap() {
        var g = GuardMachine(); g.start(uptime: 0)
        var calm = FusedReading.none(at: 0); calm.status = .calm
        for t in 0..<100 { _ = g.update(calm, uptime: Double(t)) }
        #expect(g.isWatching && g.blindTotal == 0)
        #expect(g.update(calm, uptime: 700).isEmpty && abs(g.blindTotal - 601) < 1)
    }
}

@MainActor @Suite struct GuardJournalGapTests {
    @Test func aRunThatNeverListenedIsInTheLog() {
        let d = TestDefaults()
        func night(until end: Int, back: Int) -> HomeEvent? {
            let j = GuardJournal(defaults: d); var g = GuardMachine()
            j.begin(at: 5000); g.start(uptime: 0)
            for t in 0..<end {
                var r = FusedReading.none(at: 0); if t >= back { r.status = .calm }
                _ = g.update(r, uptime: Double(t)); j.beat(at: 5000 + Double(t), g)
            }
            return j.end(at: 5000 + Double(end), .user)
        }
        let never = night(until: 7270, back: .max)
        guard case .guardRun(let run) = never?.note else { Issue.record("no row"); return }
        #expect(never!.start == 5060 && run.neverArmed == true && run.blind > 7190)
        #expect(run.remarks == ["hiç dinleyemedi", "2 sa yeterli ölçüm yoktu"])
        #expect(AppLanguage.using(.english) { run.remarks } == ["never got to listen", "not enough data for 2 h"])
        // Blind first, armed later: one row from the start with its gap.
        let late = night(until: 1000, back: 300)
        guard case .guardRun(let run) = late?.note else { Issue.record("no row"); return }
        #expect(late!.start == 5060 && run.neverArmed == nil && abs(run.blind - 240) < 2)
        // Stopped before anything was wrong or armed.
        #expect(night(until: 63, back: 0) == nil && night(until: 15, back: .max) == nil)
        let usual = night(until: 200, back: 0)
        #expect(usual?.note == .guardRun(GuardRun(end: .user, blind: 0)) && usual!.start == 5066)
    }
}
