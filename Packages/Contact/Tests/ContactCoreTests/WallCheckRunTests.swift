import Foundation
import RadarKit
import Testing
@testable import ContactCore

/// A user, a wall and the real pipeline.
private struct Visit {
    var rig: Rig
    var run: WallCheckRun
    var steps: [WallCheckRun.Step] = [.place]

    init(seed: UInt64, noise: Double = 0.001, isDemo: Bool = false) {
        rig = Rig(seed: seed); rig.wall.vibrationNoise = noise
        rig.pipeline.wall = .untested
        run = WallCheckRun(isDemo: isDemo)
    }
    mutating func pass(_ seconds: Double, motion: Bool = true) {
        var r = run, list = steps
        let p = rig.pipeline
        var time = rig.time
        rig.run(seconds, motion: motion) { s in
            // The clock goes on when the samples do not.
            time += 0.1
            r.update(s, p.takeNumbers(), at: time)
            if r.step != list.last { list.append(r.step) }
        }
        run = r; steps = list
    }
    /// Up to a step, at most `limit` seconds.
    mutating func pass(until step: WallCheckRun.Step, limit: Double = 60) {
        let end = rig.time + limit
        while run.step != step, rig.time < end { pass(0.1 + 1e-9) }
    }
    mutating func knock(_ n: Int = 3, vibration: Double = 0.02, sound: Double = 0.04) {
        for i in 0..<n { rig.wall.thumps.append(.init(time: rig.time + 1 + 0.8 * Double(i), vibration: vibration, sound: sound)) }
    }
    mutating func walk(vibration: Double, sound: Double) {
        rig.wall.steps(from: rig.time + 0.5, count: 33, cadence: 1.75, jitter: 0.04, vibration: vibration, sound: sound)
    }
    /// The whole visit without trouble.
    mutating func complete(knock k: (Double, Double) = (0.02, 0.04), step s: (Double, Double)) {
        pass(until: .knocks); knock(vibration: k.0, sound: k.1)
        pass(until: .briefing, limit: 22)
        run.skipKnocks()
        run.start()
        pass(until: .walk); walk(vibration: s.0, sound: s.1)
        pass(until: .result)
    }
    /// The hand takes the phone, for good.
    mutating func pickUp() { rig.shake = Disturbance.hand(from: rig.time, to: rig.time + 30) }
}

@Suite struct WallCheckRunTests {
    @Test func aGoodWallGoesThroughEveryStepByItself() throws {
        var v = Visit(seed: 1)
        v.complete(step: (0.01, 0.02))
        #expect(v.steps == [.place, .learning, .knocks, .briefing, .travel, .walk, .still, .result])
        let c = try #require(v.run.check(place: " Salon "))
        #expect(c.verdict == .good && c.isPassed && c.place == "Salon" && !c.simulated)
        #expect(c.tapsFelt == 3 && c.tapsHeard == 3)
        #expect((26...34).contains(c.stepsFelt) && (28...34).contains(c.stepsHeard) && c.falseFelt == 0 && c.falseHeard <= 1)
        #expect((0.0012...0.002).contains(c.noise) && (0.008...0.03).contains(c.peak))
        #expect(WallCheckAdvice(c, isMicrophoneOn: true, isLyingFlat: false, failedBefore: 0) == nil)
        let line = try #require(v.run.timeline)
        #expect(line.walkEnd == 20 && line.stillStart == 24 && abs(line.length - 40) < 0.2 && line.beats.allSatisfy { (0..<line.length).contains($0.time) })
    }

    /// 5 mg at 1 mg noise: hardly a step stands out alone, but the rhythm does.
    @Test func leavingTheAppDuringTheWalkIsNotCalledAMovedPhone() {
        var v = Visit(seed: 3)
        v.pass(until: .knocks); v.knock(); v.pass(until: .briefing, limit: 22)
        v.run.leave()
        #expect(v.run.interruption == nil && v.run.step == .briefing, "nothing is lost before the walk")
        v.run.skipKnocks(); v.run.start(); v.pass(until: .walk)
        v.run.leave()
        v.pass(5, motion: false)
        #expect(v.run.interruption == .left && v.run.check(place: "") == nil)
        v.run.repeatWalk()
        #expect(v.run.interruption == nil && v.run.step == .learning)
    }

    @Test func stepsThatStandOutOnlyTogetherAreCounted() throws {
        var passed = 0
        for seed in UInt64(0)..<8 {
            var v = Visit(seed: 20 + seed)
            v.complete(step: (0.005, 0))
            let c = try #require(v.run.check(place: ""))
            if c.isPassed { passed += 1 }
            #expect(c.stepsHeard <= 2)
        }
        #expect(passed >= 7, "\(passed) of 8")
    }

    @Test func aWallThatPassesNothingIsAResultToo() throws {
        for seed in UInt64(0)..<6 {
            var v = Visit(seed: 40 + seed)
            v.complete(knock: (0, 0), step: (0.0005, 0))
            let c = try #require(v.run.check(place: ""))
            #expect(c.verdict == .deaf && c.tapsFelt == 0, "\(c)")
        }
    }

    @Test func stepsOnlyHeardAndKnocksOnlyFeltAreToldApart() throws {
        var heard = Visit(seed: 51)
        heard.complete(knock: (0, 0.04), step: (0, 0.02))
        let a = try #require(heard.run.check(place: ""))
        #expect(a.verdict == .soundOnly && a.tapsFelt == 0 && a.tapsHeard == 3)
        var knocks = Visit(seed: 52)
        knocks.complete(step: (0, 0))
        #expect(try #require(knocks.run.check(place: "")).verdict == .weak)
    }

    /// Something thumps on while everybody stands still.
    @Test func whatGoesOnWithoutTheWalkerDoesNotCountForTheWall() throws {
        var v = Visit(seed: 53)
        v.pass(until: .knocks); v.knock(); v.pass(until: .briefing); v.run.start(); v.pass(until: .walk)
        v.rig.wall.steps(from: v.rig.time, count: 70, cadence: 1.7, jitter: 0.05, vibration: 0.01)
        v.pass(until: .result)
        let c = try #require(v.run.check(place: ""))
        #expect(!c.isPassed && c.falseFelt >= 15, "\(c)")
        #expect(WallCheckAdvice(c, isMicrophoneOn: true, isLyingFlat: false, failedBefore: 5) == .removeSource)
    }

    @Test func missingKnocksOfferAWayOnAfterAWhile() {
        var v = Visit(seed: 54)
        v.pass(until: .knocks); v.knock(1); v.pass(10)
        #expect(v.run.step == .knocks && v.run.tapsFelt == 1 && !v.run.isWaitingLong)
        v.pass(12)
        #expect(v.run.isWaitingLong)
        v.run.repeatKnocks()
        #expect(v.run.tapsFelt == 0 && !v.run.isWaitingLong)
        v.knock(2); v.pass(5); v.run.skipKnocks()
        #expect(v.run.step == .briefing && v.run.tapsFelt == 2, "\(v.run.beats) \(v.rig.time)")
        // Nothing goes on until the user has read what comes.
        v.pass(30)
        #expect(v.run.step == .briefing)
    }

    @Test func thePhoneIsAskedToStandNotToLie() {
        var v = Visit(seed: 55)
        // On its back on the floor.
        v.rig.shake = { _ in (SIMD3(0, 0.98, -0.8), .zero) }
        v.pass(15)
        #expect(v.run.step == .place && v.run.readiness.isLyingFlat && v.run.readiness.isStill && v.run.readiness.hasVibration)
        v.run.acceptLyingFlat()
        v.pass(until: .knocks)
        #expect(v.run.step == .knocks)
    }

    @Test func noMicrophoneIsSaidButDoesNotStopTheCheck() {
        var v = Visit(seed: 56)
        v.rig.withSound = false
        v.pass(1)
        #expect(v.run.readiness.hasMicrophone == nil)
        v.pass(until: .knocks)
        #expect(v.run.step == .knocks && v.run.readiness.hasMicrophone == false)
        v.knock(); v.pass(until: .briefing, limit: 10)
        #expect(v.run.step == .briefing && v.run.tapsFelt == 3 && v.run.tapsHeard == 0)
    }

    @Test func movingThePhoneDuringTheKnocksLearnsQuietAgainAndGoesOn() {
        var v = Visit(seed: 57)
        v.pass(until: .knocks)
        v.rig.shake = Disturbance.hand(from: v.rig.time + 0.5, to: v.rig.time + 3)
        v.pass(2)
        #expect(v.run.step == .learning && v.run.isLearningAgain)
        v.pass(until: .knocks)
        #expect(v.run.step == .knocks && !v.run.isLearningAgain && v.run.interruption == nil)
    }

    @Test func movingThePhoneDuringTheWalkAsksForAnotherWalkOnly() throws {
        var v = Visit(seed: 58)
        v.pass(until: .knocks); v.knock(); v.pass(until: .briefing); v.run.start(); v.pass(until: .walk)
        v.pass(6)
        v.rig.shake = Disturbance.hand(from: v.rig.time, to: v.rig.time + 3)
        v.pass(6)
        #expect(v.run.interruption == .moved && v.run.check(place: "") == nil)
        v.run.repeatWalk()
        v.pass(until: .briefing)
        #expect(v.run.interruption == nil && v.run.tapsFelt == 3)
        v.run.start(); v.pass(until: .walk); v.walk(vibration: 0.01, sound: 0.02); v.pass(until: .result)
        let c = try #require(v.run.check(place: ""))
        #expect(c.isPassed, "\(c)")
    }

    @Test func aStreamThatStopsIsNotASilentWall() {
        var v = Visit(seed: 59)
        v.pass(until: .knocks); v.knock(); v.pass(until: .briefing); v.run.start(); v.pass(until: .walk)
        v.pass(5, motion: false)
        #expect(v.run.interruption == .noData && v.run.check(place: "") == nil)
    }

    @Test(arguments: [(9.0, false), (17.0, true)]) func comingBackEarlyIsFineAfterAWhile(after: Double, isEnough: Bool) throws {
        var v = Visit(seed: 60)
        v.pass(until: .knocks); v.knock(); v.pass(until: .briefing); v.run.start(); v.pass(until: .walk)
        v.walk(vibration: 0.01, sound: 0.02)
        v.pass(until: .still); v.pass(after); v.pickUp(); v.pass(2)
        #expect((v.run.step == .result) == isEnough && (v.run.interruption == .moved) == !isEnough)
        if isEnough {
            let c = try #require(v.run.check(place: ""))
            #expect(c.isPassed, "\(c)")
        }
    }

    /// Starting the countdown touches the phone; the walk does not begin before it listens again.
    @Test func theWalkWaitsUntilThePhoneListens() {
        var v = Visit(seed: 61)
        v.pass(until: .knocks); v.knock(); v.pass(until: .briefing)
        v.run.travel = 5; v.run.start()
        v.rig.shake = Disturbance.hand(from: v.rig.time, to: v.rig.time + 3)
        v.pass(6)
        #expect(v.run.step == .travel && v.run.secondsLeft == 0)
        v.pass(until: .walk, limit: 15)
        #expect(v.run.step == .walk && v.run.interruption == nil && v.run.secondsLeft == 20)
    }

    @Test func aDemoCheckSaysSo() throws {
        var v = Visit(seed: 62, isDemo: true)
        v.complete(step: (0.01, 0.02))
        #expect(try #require(v.run.check(place: "x")).simulated)
    }

    @Test func adviceIsOneStepAndChangesWithTheTries() {
        func check(taps: Int, felt: Int, heard: Int = 0, stray: Int = 0) -> WallCheck {
            WallCheck(place: "", tapsFelt: taps, tapsHeard: taps, stepsFelt: felt, stepsHeard: heard, falseFelt: stray, falseHeard: 0, noise: 0, peak: 0)
        }
        func advice(_ c: WallCheck, mic: Bool = true, flat: Bool = false, before: Int = 0) -> WallCheckAdvice? {
            WallCheckAdvice(c, isMicrophoneOn: mic, isLyingFlat: flat, failedBefore: before)
        }
        #expect(advice(check(taps: 0, felt: 0)) == .touchTheWall && advice(check(taps: 0, felt: 0), flat: true) == .otherSpot)
        #expect(advice(check(taps: 3, felt: 0), mic: false) == .turnOnMicrophone)
        #expect(advice(check(taps: 3, felt: 0)) == .floor && advice(check(taps: 3, felt: 0), before: 1) == .otherSpot)
        #expect(advice(check(taps: 3, felt: 0), before: 3) == .secondPhone)
        #expect(advice(check(taps: 3, felt: 12, stray: 10)) == .removeSource)
        for a in [WallCheckAdvice.removeSource, .turnOnMicrophone, .touchTheWall, .floor, .otherSpot, .secondPhone] {
            let t = Phrase { a.title + "|" + a.text }
            #expect(t.turkish != t.english && !t.english.contains("ı"))
        }
    }
}
