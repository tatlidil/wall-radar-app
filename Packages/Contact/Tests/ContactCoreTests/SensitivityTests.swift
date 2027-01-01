import Foundation
import simd
import RadarKit
import Testing
@testable import ContactCore

/// The whole way from samples to what the home screen says.
struct Watch {
    var rig: Rig
    var fusion = FusionEngine()
    var said: [HomeStatus] = []
    var hinted = false
    init(_ rig: Rig) { self.rig = rig; fusion.setState(.contact, .running) }

    mutating func run(_ seconds: Double) {
        var f = fusion, new: [HomeStatus] = [], hint = hinted, n = 0
        rig.run(seconds) { s in
            n += 1
            guard s.phase == .listening, n % 2 == 0 else { return }
            f.ingest(s.evidence(at: s.time, sound: nil, simulated: false), at: s.time)
            let r = f.evaluate(at: s.time)
            new.append(r.status); if r.hintsMotion { hint = true }
        }
        fusion = f; said += new; hinted = hint
    }
    var alarmed: Bool { said.contains(.motion) }
}

/// Runs in parallel, one seed each. Returns how many said yes.
func votes(_ n: Int, _ body: @escaping @Sendable (UInt64) -> Bool) async -> Int {
    await withTaskGroup(of: Bool.self) { g in
        for i in 0..<n { g.addTask { body(UInt64(i)) } }
        return await g.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
}

/// device-1. Before, twelve steps of 6 mg at 1 mg noise were found in 12 % of the walks and of 4 mg in none.
@Suite struct Sensitivity {
    private static func walk(_ seed: UInt64, noise: Double, step: Double, sound: Double = 0) -> Watch {
        var w = Watch(calibrated(seed: 4000 + seed, noise: noise))
        w.run(20)
        w.rig.wall.steps(from: w.rig.time + 1, count: 12, cadence: 1.5 + 0.03 * Double(seed % 20), vibration: step, sound: sound)
        w.run(12)
        return w
    }

    @Test(arguments: [(0.0004, 0.002), (0.001, 0.005), (0.0015, 0.008)]) func findsFaintWalks(noise: Double, step: Double) async {
        let found = await votes(20) { Self.walk($0, noise: noise, step: step).alarmed }
        #expect(found >= 17, "\(found) of 20 at \(step * 1000) mg in \(noise * 1000) mg")
    }

    /// A walk under the limit is missed, and nobody claims anything about it.
    @Test func stepsBelowTheLimitAreNotInvented() async {
        let found = await votes(20) { Self.walk($0, noise: 0.0015, step: 0.0015).alarmed }
        #expect(found == 0)
    }

    /// The steps themselves are no part of quiet: whoever walks on and on does not fade out.
    @Test func aLongWalkDoesNotHideItself() {
        var rig = calibrated(seed: 5)
        rig.run(20)
        let start = rig.time
        rig.wall.steps(from: start + 0.2, count: 105, cadence: 1.75, jitter: 0.05, vibration: 0.006, sound: 0)
        var felt = Set<Double>()
        rig.run(60) { s in s.impulses.forEach { felt.insert($0.time) } }
        let share = (0..<6).map { k in felt.filter { Int(($0 - start) / 10) == k }.count }
        #expect(share.allSatisfy { $0 >= 14 }, "\(share)")
    }

    /// Chance must not go on where the feet have stopped.
    @Test(arguments: [0.005, 0.01, 0.02]) func aRhythmEndsWithTheWalk(step: Double) async {
        let late = await votes(20) { seed in
            var rig = calibrated(seed: 9500 + seed, noise: 0.001)
            rig.run(20)
            rig.wall.steps(from: rig.time + 0.5, count: 33, cadence: 1.75, jitter: 0.04, vibration: step, sound: 0.02)
            let last = rig.wall.thumps.last!.time
            rig.run(20)
            var beats = 0
            rig.run(12) { s in beats = max(beats, s.faintBeats.filter { $0 > last + 0.4 }.count) }
            return beats >= 3
        }
        #expect(late <= 3, "\(late) of 20")
    }

    /// The wall may ring at another pitch and move in another direction.
    @Test(arguments: [16.0, 22, 33, 40]) func findsThemOnOtherWalls(ring: Double) async {
        let found = await votes(16) { seed in
            var w = Watch(calibrated(seed: 5000 + seed, noise: 0.001))
            w.rig.wall.ring = ring; w.rig.wall.direction = simd_normalize(SIMD3(0.8, -0.5, 0.2))
            w.run(20)
            w.rig.wall.steps(from: w.rig.time + 1, count: 12, cadence: 1.8, vibration: 0.006, sound: 0)
            w.run(11)
            return w.alarmed
        }
        #expect(found >= 14, "\(found) of 16 at \(ring) Hz")
    }

    @Test func aFaintRhythmIsShownBeatByBeat() throws {
        var rig = calibrated(seed: 3, noise: 0.001)
        rig.run(20)
        rig.wall.steps(from: rig.time + 1, count: 14, cadence: 1.8, vibration: 0.005, sound: 0)
        let truth = rig.wall.thumps.map(\.time)
        rig.run(9)
        let s = rig.now, train = try #require(s.train)
        #expect(train.isFaint && s.faintBeats.count >= 6)
        let near = s.faintBeats.filter { b in truth.contains { abs($0 - b) < 0.06 } }.count
        #expect(Double(near) >= 0.8 * Double(s.faintBeats.count))
        #expect(ContactWording.detail(s).hasPrefix("yaklaşık ") && ContactWording.detail(s).contains("çok hafif ritim 1,"))
        #expect(AppLanguage.using(.english) { ContactWording.detail(s) }.contains("very faint rhythm 1."))
    }

    /// Two hours of nothing at each noise.
    @Test(arguments: [0.0004, 0.001, 0.0015]) func quietStaysQuiet(noise: Double) async {
        let alarms = await votes(12) { seed in
            var w = Watch(calibrated(seed: 6000 + seed, noise: noise))
            w.run(600)
            return w.alarmed
        }
        #expect(alarms == 0)
        // Nor does the sensor's own noise look like something every few minutes.
        let hints = await votes(12) { seed in
            var w = Watch(calibrated(seed: 6000 + seed, noise: noise))
            w.run(600)
            return w.hinted
        }
        #expect(hints <= 2, "\(hints) of 12 stretches of ten minutes")
    }

    /// Vehicles with two or three axles. Before, 48 certain alarms an hour at 1 mg.
    @Test func trafficIsAHintAtMost() async {
        let alarms = await votes(12) { seed in
            var w = Watch(calibrated(seed: 7000 + seed, noise: 0.001))
            w.run(20)
            var t = w.rig.time + 5
            while t < w.rig.time + 300 {
                for i in 0..<(2 + Int(seed) % 2) {
                    w.rig.wall.thumps.append(.init(time: t + 0.22 * Double(i), vibration: 0.004 * pow(2, Double(seed % 3)), sound: 0.01))
                }
                t += 21 + Double((seed &* 7) % 11)
            }
            w.run(305)
            return w.alarmed
        }
        #expect(alarms <= 1, "\(alarms) of 12 stretches of five minutes")
    }
}

/// device-3
@Suite struct HeardOnly {
    private func walk(_ seed: UInt64, vibration: Double = 0, jitter: Double = 0.04) -> (Watch, ContactSnapshot) {
        var w = Watch(calibrated(seed: 800 + seed, noise: 0.001))
        w.run(20)
        w.rig.wall.steps(from: w.rig.time + 1, count: 14, cadence: 1.8, jitter: jitter, vibration: vibration, sound: 0.02)
        w.run(8)
        return (w, w.rig.now)
    }

    @Test func stepsOnlyTheMicrophoneHearsAreAWeakHint() {
        var hints = 0
        for seed in UInt64(0)..<10 {
            let (w, s) = walk(seed)
            #expect(!w.alarmed && s.motion < 0.5)
            if w.hinted { hints += 1 }
        }
        #expect(hints >= 8)
    }

    /// 3 mg at 1 mg noise is never felt step by step. The microphone gives the times, and there the wall moved as well.
    @Test func theMicrophoneVouchesForStepsTooFaintToFeel() async {
        let with = await votes(20) { seed in walk(seed, vibration: 0.004).0.alarmed }
        #expect(with >= 14, "\(with) of 20")
        let without = await votes(20) { seed in walk(seed, vibration: 0).0.alarmed }
        #expect(without == 0, "\(without) of 20")
    }
}

/// device-4
@Suite struct LoneThumps {
    @Test(arguments: [0.01, 0.02, 0.1], [0.0, 0.04]) func oneThumpIsOneHint(vibration: Double, sound: Double) {
        var w = Watch(calibrated(seed: 21, noise: 0.001))
        w.run(20)
        w.rig.wall.thumps = [.init(time: w.rig.time + 1, vibration: vibration, sound: sound)]
        w.run(2.5)
        #expect(w.rig.now.isLone && w.rig.now.motion >= 0.5)
        w.run(8)
        #expect(!w.alarmed && w.hinted)
    }

    @Test func twelveThumpsInAnHourRaiseNoAlarm() {
        var w = Watch(calibrated(seed: 22, noise: 0.001))
        for i in 0..<12 { w.rig.wall.thumps.append(.init(time: w.rig.time + 60 + 300 * Double(i), vibration: 0.015, sound: 0.03)) }
        w.run(3600)
        #expect(!w.alarmed && w.hinted)
    }

    @Test func aDoorIsNotAWalk() {
        var w = Watch(calibrated(seed: 23, noise: 0.001))
        w.run(20)
        // Latch, then slam.
        w.rig.wall.thumps = [.init(time: w.rig.time + 1, vibration: 0.02, sound: 0.04), .init(time: w.rig.time + 1.35, vibration: 0.05, sound: 0.1)]
        w.run(10)
        #expect(!w.alarmed && w.hinted)
    }

    /// Chance fills the gaps between a few heavy blows, but noise is not of their kind.
    @Test(arguments: [0.01, 0.02, 0.05]) func threeKnocksAreNoFaintWalk(strength: Double) async {
        let alarms = await votes(30) { seed in
            var w = Watch(calibrated(seed: 9000 + seed, noise: 0.001))
            w.run(20)
            for i in 0..<3 { w.rig.wall.thumps.append(.init(time: w.rig.time + 1 + (0.5 + 0.05 * Double(seed % 20)) * Double(i), vibration: strength, sound: 0)) }
            w.run(6)
            return w.alarmed
        }
        #expect(alarms <= 3, "\(alarms) of 30")
    }

    @Test func severalThumpsApartAreMovementWithoutARhythm() {
        #expect(ContactPipeline.areSeveralSteps([1, 1.8, 2.3, 3.6, 4.2]))
        #expect(!ContactPipeline.areSeveralSteps([1, 1.2, 1.4, 1.6, 1.8, 2, 2.2]), "one lorry")
        #expect(!ContactPipeline.areSeveralSteps([1, 1.8, 2.3, 3.6]))
    }
}

/// device-2
@Suite struct WallTrustTests {
    private func check(_ felt: Int, heard: Int = 0) -> WallCheck {
        WallCheck(place: "a", tapsFelt: felt > 0 ? 3 : 0, tapsHeard: 0, stepsFelt: felt, stepsHeard: heard, falseFelt: 0, falseHeard: 0, noise: 0, peak: 0)
    }

    @Test func onlyAPassedCheckIsProof() {
        #expect(WallTrust(nil) == .untested && WallTrust(check(20)) == .proven)
        #expect(WallTrust(check(5)) == .failed(.weak) && WallTrust(check(0)) == .failed(.deaf) && WallTrust(check(0, heard: 20)) == .failed(.soundOnly))
    }

    @Test(arguments: [WallTrust.untested, .failed(.weak), .failed(.soundOnly), .failed(.deaf), .proven], [false, true])
    func silenceIsCalmOnlyOnAProvenWall(wall: WallTrust, radio: Bool) {
        var rig = calibrated(seed: 31, noise: 0.001)
        rig.pipeline.wall = wall
        var f = FusionEngine(), said: Set<HomeStatus> = [], why = String()
        rig.run(60) { s in
            f.ingest(s.evidence(at: s.time, sound: nil, simulated: false), at: s.time)
            if radio { f.ingest(Evidence(kind: .radio, time: s.time, motion: 0.1, confidence: 0.55, detail: .empty), at: s.time) }
            let r = f.evaluate(at: s.time)
            said.insert(r.status); why = r.explanation
        }
        #expect(said.contains(.calm) == (wall == .proven))
        if wall == .untested { #expect(why == "Darbe yok. Bu duvardan adım duyulup duyulmadığı bilinmiyor.") }
        // Movement counts as much as ever.
        rig.wall.steps(from: rig.time + 1, count: 10, cadence: 1.9, vibration: 0.02)
        rig.run(5)
        #expect(rig.now.motion > 0.7 && rig.now.confidence >= 0.62)
    }
}

@Suite struct Clocks {
    @Test(arguments: [0.004, 0.010]) func aTickingClockIsSoonKnown(tick: Double) async {
        let long = await votes(10) { seed in
            var w = Watch(calibrated(seed: 900 + seed, noise: 0.0004))
            var t = w.rig.time + 0.4
            while t < w.rig.time + 400 { w.rig.wall.thumps.append(.init(time: t, vibration: tick, sound: 0.005)); t += 1 }
            w.run(100)
            let before = w.said.count
            w.run(295)
            return w.said[before...].filter { $0 == .motion }.count > 30
        }
        #expect(long <= 2, "\(long) of 10 clocks still counted as movement after 100 s")
    }
}

@Suite struct Numbers {
    @Test func peakRmsAndRateOfWhatWasMeasured() throws {
        var rig = calibrated(seed: 41, noise: 0.001)
        _ = rig.pipeline.takeNumbers()
        rig.run(5)
        let quiet = rig.pipeline.takeNumbers()
        // 1 mg on each of three axes, less what the high-pass takes away.
        #expect((0.0012...0.0018).contains(quiet.rms) && quiet.peak < 0.006 && abs(quiet.rate - 100) < 3)
        #expect(quiet.spectrum.count >= 4 && (quiet.soundLevel ?? 0) < -40)
        rig.wall.thumps = [.init(time: rig.time + 1, vibration: 0.05, sound: 0.1)]
        rig.run(3)
        let loud = rig.pipeline.takeNumbers()
        #expect((0.025...0.06).contains(loud.peak) && (loud.soundLevel ?? -100) > -40)
        #expect(rig.pipeline.takeNumbers() == ContactNumbers(rate: loud.rate))
    }

    @Test func learningAgainStartsWithANewQuiet() {
        var rig = calibrated(seed: 42)
        rig.wall.thumps = [.init(time: rig.time + 1, vibration: 0.05, sound: 0.1)]
        rig.run(1.2)
        rig.pipeline.relearn()
        rig.run(1)
        guard case .calibrating = rig.now.phase else { Issue.record("\(rig.now.phase)"); return }
        #expect(rig.now.impulses.isEmpty)
        rig.run(6)
        #expect(rig.now.phase == .listening)
    }
}

/// A bass that shakes the wall, with a break after every 28 beats and an extra beat in between.
@Suite struct MusicInTheWall {
    private static func play(_ w: inout Watch, _ seconds: Double, vibration: Double) {
        let beat = 60.0 / 124, start = w.rig.time + 1
        for k in 0..<Int(seconds / beat) where k % 32 < 28 {
            w.rig.wall.thumps.append(.init(time: start + beat * Double(k), vibration: vibration, sound: 0.03))
            if k % 4 == 2 { w.rig.wall.thumps.append(.init(time: start + beat * (Double(k) + 0.25), vibration: vibration * 0.4, sound: 0.015)) }
        }
        w.run(seconds)
    }

    /// Nobody can know the first beats. Before, every other break brought a new certain alert, about fifteen an hour.
    @Test(arguments: [0.0004, 0.001]) func breaksDoNotMakeItAWalk(noise: Double) async {
        let seconds = await withTaskGroup(of: Double.self) { g in
            for seed in UInt64(0)..<8 { g.addTask {
                var w = Watch(calibrated(seed: 1200 + seed, noise: noise))
                w.run(20)
                Self.play(&w, 60, vibration: 0.008)
                let before = w.said.count
                Self.play(&w, 300, vibration: 0.008)
                return Double(w.said[before...].filter { $0 == .motion }.count) / Double(w.said.count - before)
            } }
            return await g.reduce(0, +) / 8
        }
        #expect(seconds < 0.012, "movement for \(seconds) of the time")
    }

    @Test func somebodyWhoWalksMeanwhileIsStillFound() async {
        let found = await votes(12) { seed in
            var w = Watch(calibrated(seed: 1300 + seed, noise: 0.001))
            w.run(20)
            Self.play(&w, 60, vibration: 0.004)
            w.rig.wall.steps(from: w.rig.time + 1, count: 50, cadence: 1.7, jitter: 0.045, vibration: 0.015, sound: 0.02)
            let before = w.said.count
            Self.play(&w, 32, vibration: 0.004)
            return w.said[before...].contains(.motion)
        }
        #expect(found >= 10, "\(found) of 12")
    }
}

@Suite struct Axles {
    /// Four even axles made a rhythm of four "steps" and a certain alert.
    @Test func fourAxlesAreAHintAtMost() {
        for seed in UInt64(0)..<8 {
            var w = Watch(calibrated(seed: 1400 + seed))
            w.run(20)
            for i in 0..<4 { w.rig.wall.thumps.append(.init(time: w.rig.time + 1 + 0.25 * Double(i), vibration: 0.012, sound: 0.01)) }
            w.run(8)
            #expect(!w.alarmed && w.hinted, "seed \(seed)")
            w.rig.wall.steps(from: w.rig.time + 1, count: 6, cadence: 3, vibration: 0.012, sound: 0.01)
            w.run(6)
            #expect(w.alarmed, "somebody who runs, seed \(seed)")
        }
    }
}

/// device-2: a wall check made in silence says nothing about the hours in which a washing machine runs.
@Suite struct LouderThanAtTheCheck {
    private func rig(seed: UInt64, machine: Double) -> Rig {
        var rig = Rig(seed: seed)
        rig.wall.vibrationNoise = 0.0006
        rig.pipeline.checkedNoise = 0.0006 * 3.0.squareRoot()
        // Running already when quiet is learned.
        rig.shake = { t in (SIMD3(0.3, 0.2, 0.9) * machine * sin(2 * .pi * 14 * t), .zero) }
        rig.run(60)
        return rig
    }

    @Test func aMachineThatRanBeforeQuietWasLearnedTakesTheProofAway() {
        let s = rig(seed: 61, machine: 0.006).now
        #expect(s.phase == .listening && !s.isNoisierThanCalibrated && s.isNoisierThanChecked && s.isShaky)
        #expect(s.quietConfidence < FusionEngine.Config().calm && s.possibleConfidence >= FusionEngine.Config().enter)
        let face = ContactReadout(state: .running, snapshot: s)
        #expect(face.value.turkish == "Emin değilim" && face.limit.english == "The wall is shaking a lot right now. Light steps may be missed.")
        #expect(ContactWording.detail(s) == "Darbe yok, ama duvar çok titriyor: hafif adımlar kaçabilir")
    }

    @Test func theSameQuietAsAtTheCheckIsCalm() {
        let s = rig(seed: 62, machine: 0).now
        #expect(!s.isShaky && s.quietConfidence >= FusionEngine.Config().calm)
        #expect(ContactReadout(state: .running, snapshot: s).value.turkish == "Sakin")
    }
}

/// On a locked phone the motion samples may stop while the microphone goes on.
@Suite struct MotionStops {
    @Test func whatIsOnlyHeardMeanwhileIsNotKept() {
        var rig = calibrated(seed: 63)
        for i in 0..<600 { rig.wall.thumps.append(.init(time: rig.time + 2 + 0.5 * Double(i), vibration: 0, sound: 0.05)) }
        rig.run(1)
        rig.run(310, motion: false)
        #expect(rig.now.phase == .noData)
        rig.wall.thumps = []
        rig.run(3)
        #expect(rig.now.impulses.isEmpty && rig.now.train == nil)
        rig.run(10)
        #expect(rig.now.phase == .listening && rig.now.motion < 0.5)
    }
}
