import Foundation
import simd
import RadarKit
import SoundAnalysis
import Testing
@testable import ContactCore

/// Feeds a pipeline the way the phone does: 100 Hz motion, 100 ms sound buffers arriving late.
struct Rig {
    var wall: SyntheticWall
    let pipeline = ContactPipeline()
    var time = 100.0
    var withSound = true
    var rateDivider = 1
    var timestampJitter = 0.0
    /// Extra motion or sound on top of the wall.
    var shake: (Double) -> (SIMD3<Double>, SIMD3<Double>) = { _ in (.zero, .zero) }
    var extraSound: (Double) -> Float = { _ in 0 }
    private var soundTime = 100.0

    /// On a wall that has passed its check, unless a test says otherwise.
    init(seed: UInt64) { wall = SyntheticWall(seed: seed); pipeline.wall = .proven }

    mutating func run(_ seconds: Double, motion: Bool = true, sound: Bool = true, each: ((ContactSnapshot) -> Void)? = nil) {
        let end = time + seconds
        var n = 0
        while time < end {
            time += 0.01; n += 1
            if motion, n % rateDivider == 0 {
                let m = wall.motion(at: time), s = shake(time)
                pipeline.addMotion(time: time + timestampJitter * wall.gaussian(), acceleration: m.acceleration + s.0, rotation: m.rotation + s.1)
            }
            if time - soundTime >= 0.15 {
                let count = Int(0.1 * SyntheticWall.soundRate)
                if withSound, sound {
                    var chunk = wall.sound(from: soundTime, count: count)
                    for i in chunk.indices { chunk[i] += extraSound(soundTime + Double(i) / SyntheticWall.soundRate) }
                    chunk.withUnsafeBufferPointer { pipeline.addSound($0, rate: SyntheticWall.soundRate, time: soundTime) }
                }
                soundTime += 0.1
            }
            if let each, n % 10 == 0 { each(pipeline.snapshot(now: time)) }
        }
    }
    var now: ContactSnapshot { pipeline.snapshot(now: time) }
}

/// `noise` per axis in g; an iPhone probably has about 0.001.
func calibrated(seed: UInt64, sound: Bool = true, noise: Double = 0.0004) -> Rig {
    var rig = Rig(seed: seed)
    rig.withSound = sound
    rig.wall.vibrationNoise = noise
    rig.run(8)
    return rig
}

@Suite struct Quiet {
    @Test func calibratesFirstAndSaysSo() {
        var rig = Rig(seed: 1)
        #expect(rig.now.phase == .noData)
        rig.wall.thumps = [.init(time: 103, vibration: 0.05, sound: 0.1)]
        var progress: [Double] = []
        rig.run(5) { if case .calibrating(let p) = $0.phase { progress.append(p) } }
        #expect(progress.count > 40 && progress == progress.sorted())
        #expect(rig.now.confidence == 0 && rig.now.impulses.isEmpty)
        rig.run(3)
        #expect(rig.now.phase == .listening)
    }

    @Test(arguments: 1...6) func quietRoomStaysQuiet(seed: Int) {
        var rig = calibrated(seed: UInt64(seed))
        var ids = Set<Double>(), highest = 0.0, rhythms = 0
        rig.run(240) { s in
            s.impulses.forEach { ids.insert($0.id) }
            highest = max(highest, s.motion)
            if s.train?.cadence != nil { rhythms += 1 }
        }
        #expect(ids.count <= 1, "false impulses in 4 minutes")
        #expect(rhythms == 0)
        if ids.isEmpty { #expect(highest < 0.5) }
    }

    @Test func machineHumIsNotAnImpulse() {
        var rig = calibrated(seed: 9)
        let start = rig.time + 1
        rig.shake = { t in
            guard t > start else { return (.zero, .zero) }
            let v = 0.008 * min(1, (t - start) / 0.4) * sin(2 * .pi * 23 * t)
            return (SIMD3(0, 0, v), .zero)
        }
        rig.extraSound = { t in t > start ? 0.02 * Float(min(1, (t - start) / 0.4)) * Float(sin(2 * .pi * 100 * t)) : 0 }
        var ids = Set<Double>()
        rig.run(30) { s in s.impulses.forEach { ids.insert($0.id) } }
        #expect(ids.count <= 1)
        #expect(rig.now.isNoisierThanCalibrated)
        #expect(rig.now.confidence < 0.7)
    }

    /// Voiced syllables, 4 a second, through the microphone only.
    @Test func voiceIsNotFootsteps() {
        var rig = calibrated(seed: 10)
        rig.extraSound = { t in
            let syllable = pow(0.5 - 0.5 * cos(2 * .pi * 4 * t), 1.2) * (0.6 + 0.4 * sin(2 * .pi * 0.37 * t))
            return Float(0.03 * syllable * (sin(2 * .pi * 125 * t) + 0.6 * sin(2 * .pi * 250 * t) + 0.4 * sin(2 * .pi * 375 * t)))
        }
        var rhythms = 0, highest = 0.0, n = 0
        rig.run(60) { s in n += 1; if s.train?.cadence != nil { rhythms += 1 }; highest = max(highest, s.motion) }
        #expect(Double(rhythms) / Double(n) < 0.03)
        #expect(highest < 0.5)
    }
}

@Suite struct Steps {
    @Test(arguments: [(1.0, 1), (1.6, 2), (1.9, 3), (2.4, 4), (3.5, 5), (4.5, 6)])
    func findsStepsAndCadence(cadence: Double, seed: Int) throws {
        var rig = calibrated(seed: UInt64(seed))
        rig.wall.steps(from: rig.time + 1, count: 10, cadence: cadence)
        let truth = rig.wall.thumps.map(\.time)
        rig.run(1 + 10 / cadence + 0.7)
        let s = rig.now, train = try #require(s.train)
        #expect((9...10).contains(train.count))
        #expect(abs(try #require(train.cadence) - cadence) < 0.06 * cadence)
        #expect(train.coincident >= 8)
        #expect(s.impulses.allSatisfy { i in truth.contains { abs($0 - i.time) < 0.05 } })
        #expect(s.motion > 0.7 && s.isTrainActive)
        rig.run(4)
        #expect(rig.now.motion < 0.5 && !rig.now.isTrainActive && rig.now.train != nil)
    }

    @Test func buriedStepsAreNotInvented() {
        var rig = calibrated(seed: 21)
        rig.wall.steps(from: rig.time + 1, count: 20, cadence: 1.9, vibration: 0.0002, sound: 0.0002)
        rig.run(12)
        #expect(rig.now.train == nil)
        #expect(rig.now.motion < 0.5)
    }

    @Test func oneMissedStepKeepsTheRhythm() throws {
        var rig = calibrated(seed: 22)
        rig.wall.steps(from: rig.time + 1, count: 9, cadence: 1.8)
        rig.wall.thumps.remove(at: 4)
        rig.run(6.5)
        #expect(abs(try #require(rig.now.train?.cadence) - 1.8) < 0.1)
    }

    @Test func oneStrayKnockKeepsTheRhythm() throws {
        var rig = calibrated(seed: 23)
        rig.wall.steps(from: rig.time + 1, count: 9, cadence: 1.5)
        rig.wall.thumps.append(.init(time: rig.wall.thumps[4].time + 0.3))
        rig.run(7.3)
        #expect(abs(try #require(rig.now.train?.cadence) - 1.5) < 0.1)
    }

    @Test func randomKnocksHaveNoRhythm() {
        var accepted = 0, trains = 0
        var noise = SyntheticWall(seed: 77)
        for _ in 0..<3000 {
            var t = 0.0
            let times = (0..<8).map { _ -> Impulse in
                // Independent knocks: exponential gaps no shorter than the refractory time.
                t += 0.16 + min(1.5, -0.5 * log(max(1e-9, 0.5 + 0.5 * erf(noise.gaussian() / 2.0.squareRoot()))))
                return Impulse(time: t, source: .both, excess: 5)
            }
            trains += 1
            if TrainAnalyzer.latest(in: times, brokenAfter: -1)?.cadence != nil { accepted += 1 }
        }
        #expect(Double(accepted) / Double(trains) < 0.05, "\(accepted) of \(trains)")
    }

    @Test func threeKnocksAreNotCalledARhythm() throws {
        var rig = calibrated(seed: 24)
        rig.wall.steps(from: rig.time + 1, count: 3, cadence: 2, jitter: 0)
        rig.run(3.2)
        let t = try #require(rig.now.train)
        #expect(t.count == 3 && t.cadence == nil)
        #expect(ContactWording.detail(rig.now) == "3 darbe, belirgin ritim yok")
    }

    @Test func endlessTickingIsFlaggedAsMachine() throws {
        var rig = calibrated(seed: 25)
        rig.wall.steps(from: rig.time + 1, count: 45, cadence: 1, jitter: 0.02)
        rig.run(20)
        #expect(rig.now.train?.isRelentless == false && rig.now.motion > 0.5)
        rig.run(20)
        #expect(rig.now.train?.isRelentless == true && rig.now.motion < 0.5)
        #expect(ContactWording.detail(rig.now).contains("makine"))
    }

    /// A clock or a drum machine keeps time better than any foot, so it is known after twelve beats, not after 30 s.
    @Test(arguments: [1.0, 2.0]) func clockworkIsFlaggedEarly(cadence: Double) {
        for seed in UInt64(1)...6 {
            var rig = calibrated(seed: 70 + seed)
            rig.wall.steps(from: rig.time + 1, count: 25, cadence: cadence, jitter: 0)
            rig.run(1 + 15 / cadence)
            #expect(rig.now.train?.isTooEven == true && rig.now.motion < 0.5, "seed \(seed)")
            #expect(ContactWording.detail(rig.now).contains("çok düzenli"))
        }
    }

    @Test func evenWalkersAreNotTakenForClockwork() {
        var flagged = 0, n = 0
        for seed in UInt64(1)...40 {
            var rig = calibrated(seed: 500 + seed)
            rig.wall.steps(from: rig.time + 1, count: 40, cadence: 1.4 + 0.02 * Double(seed), jitter: 0.025)
            rig.run(18) { s in if s.isTrainActive { n += 1; if s.train?.isTooEven == true { flagged += 1 } } }
        }
        #expect(n > 5000)
        #expect(Double(flagged) / Double(n) < 0.01, "\(flagged) of \(n)")
    }

    @Test(arguments: [(1.5, StrengthTrend.stronger), (-1.5, .weaker), (0, .steady)])
    func strengthTrend(slope: Double, expected: StrengthTrend) {
        var right = 0
        for seed in 1...10 {
            var rig = calibrated(seed: UInt64(300 + seed))
            rig.wall.steps(from: rig.time + 1, count: 10, cadence: 2, vibration: slope < 0 ? 0.02 : 0.006, dBPerStep: slope)
            rig.run(6.6)
            if rig.now.train?.trend == expected { right += 1 }
        }
        #expect(right >= 8, "\(right) of 10")
    }
}

@Suite struct Fusion {
    private func reading(vibration: Double, sound: Double, count: Int = 1) -> ContactSnapshot {
        var rig = calibrated(seed: 31)
        rig.wall.steps(from: rig.time + 1, count: count, cadence: 2, vibration: vibration, sound: sound, variation: 0)
        rig.run(1 + Double(count) / 2 + 0.5)
        return rig.now
    }

    @Test func bothSensorsCountMore() {
        let both = reading(vibration: 0.01, sound: 0.02), shaken = reading(vibration: 0.01, sound: 0), heard = reading(vibration: 0, sound: 0.02)
        #expect(both.impulses.map(\.source) == [.both])
        #expect(shaken.impulses.map(\.source) == [.vibration])
        #expect(heard.impulses.map(\.source) == [.sound])
        #expect(both.motion > shaken.motion && shaken.motion > heard.motion)
        #expect(shaken.motion >= 0.5 && heard.motion < 0.5)
        // A rhythm does not make sound alone believable: music on this side of the wall has one too.
        #expect(reading(vibration: 0, sound: 0.02, count: 8).motion < 0.5)
        #expect(reading(vibration: 0.01, sound: 0.02, count: 8).motion > 0.8)
    }

    @Test func worksWithoutMicrophoneButTrustsItLess() throws {
        var rig = calibrated(seed: 32, sound: false)
        rig.run(20)
        #expect(!rig.now.microphoneLive && rig.now.confidence <= 0.7)
        rig.wall.steps(from: rig.time + 1, count: 8, cadence: 1.9)
        rig.run(5.8)
        #expect(abs(try #require(rig.now.train?.cadence) - 1.9) < 0.12)
        #expect(rig.now.train?.coincident == 0)
    }

    @Test func mutedMicrophoneIsNotLive() {
        let rig = calibrated(seed: 33, sound: false)
        let zeros = [Float](repeating: 0, count: 1600)
        zeros.withUnsafeBufferPointer { rig.pipeline.addSound($0, rate: 16_000, time: rig.time - 0.1) }
        #expect(!rig.now.microphoneLive)
    }
}

/// Things that fooled the sensor or made it say more than it knew.
@Suite struct Honesty {
    private static let needed = FusionEngine.Config()

    /// A washing machine starts after calibration: strong steps still count in full, silence no longer means calm.
    @Test(arguments: [true, false]) func shakyWallProvesMotionButNotCalm(sound: Bool) throws {
        var rig = calibrated(seed: 80, sound: sound)
        rig.run(20)
        #expect(!rig.now.isNoisierThanCalibrated && rig.now.quietConfidence == rig.now.confidence)
        if sound { #expect(rig.now.quietConfidence >= Self.needed.calm) }
        let start = rig.time
        rig.shake = { t in (SIMD3(0, 0, 0.003 * min(1, max(0, t - start) / 0.4) * sin(2 * .pi * 25 * t)), .zero) }
        rig.run(30)
        #expect(rig.now.isNoisierThanCalibrated && rig.now.motion < 0.5)
        #expect(rig.now.quietConfidence < Self.needed.calm && rig.now.confidence < Self.needed.enter)
        rig.wall.steps(from: rig.time + 1, count: 8, cadence: 1.9, vibration: 0.03, sound: 0.04)
        rig.run(5)
        let e = rig.now.evidence(at: 0, sound: nil, simulated: false)
        #expect(e.motion > 0.7 && e.confidence >= Self.needed.enter)
        #expect(try #require(e.quietConfidence) < Self.needed.calm)
    }

    /// The same shaky wall in guard mode: strong steps still raise an alert, so it must not report that none is possible.
    @Test(arguments: [true, false]) func shakyWallCanStillAlert(sound: Bool) {
        var rig = calibrated(seed: 84, sound: sound)
        var fusion = FusionEngine(), config = GuardMachine.Config(), actions: [GuardMachine.Action] = []
        config.exitDelay = 0
        var machine = GuardMachine(config: config), n = 0
        fusion.setState(.contact, .running)
        machine.start(uptime: rig.time)
        func look(_ s: ContactSnapshot) {
            fusion.ingest(s.evidence(at: s.time, sound: nil, simulated: false), at: s.time)
            n += 1
            if n % 5 == 0 { actions += machine.update(fusion.evaluate(at: s.time), uptime: s.time) }
        }
        rig.run(30, each: look)
        let start = rig.time
        rig.shake = { t in (SIMD3(0, 0, 0.003 * min(1, max(0, t - start) / 0.4) * sin(2 * .pi * 25 * t)), .zero) }
        rig.run(60, each: look)
        #expect(rig.now.isNoisierThanCalibrated && actions == [.armed])
        rig.wall.steps(from: rig.time + 1, count: 10, cadence: 1.9, vibration: 0.03, sound: 0.04)
        rig.run(8, each: look)
        #expect(actions == [.armed, .alert(certain: true)])
    }

    /// Kick drum and a quiet bass line, through the microphone only.
    static func music(from start: Double, bpm: Double, level: Double) -> (Double) -> Float {
        { t in
            guard t > start else { return 0 }
            let beat = 60 / bpm, s = (t - start).truncatingRemainder(dividingBy: beat)
            return Float(level * (exp(-s / 0.05) * sin(2 * .pi * 55 * s) + 0.03 * sin(2 * .pi * 82 * t)))
        }
    }

    @Test(arguments: [100.0, 120, 128], [0.01, 0.02, 0.05]) func musicInTheMicrophoneIsNotMotion(bpm: Double, level: Double) {
        var rig = calibrated(seed: 81)
        rig.extraSound = Self.music(from: rig.time + 1, bpm: bpm, level: level)
        var highest = 0.0, heard = 0
        rig.run(40) { s in
            highest = max(highest, s.motion)
            if ContactWording.detail(s).contains("yalnız mikrofonda ritim") { heard += 1 }
        }
        #expect(highest < 0.5)
        #expect(heard > 100, "the rhythm is still shown, as sound")
    }

    /// One real knock counts by itself, but does not turn the music around it into steps.
    @Test func oneKnockDoesNotVouchForTheMusic() {
        var rig = calibrated(seed: 82)
        rig.extraSound = Self.music(from: rig.time + 1, bpm: 120, level: 0.03)
        rig.run(8)
        rig.wall.thumps = [.init(time: rig.time + 0.25, vibration: 0.02, sound: 0)]
        rig.run(1.5)
        #expect(rig.now.motion >= 0.5)
        rig.run(2.5)
        #expect(rig.now.motion < 0.5)
    }

    /// Steps so light that the accelerometer catches only some of them are still steps.
    @Test func partlyFeltStepsStillCount() {
        var rig = calibrated(seed: 83)
        rig.wall.steps(from: rig.time + 1, count: 12, cadence: 1.9, vibration: 0, sound: 0.02)
        for i in stride(from: 1, to: 12, by: 3) { rig.wall.thumps[i].vibration = 0.008 }
        rig.run(7.6)
        #expect(rig.now.train?.felt == 4 && rig.now.train?.cadence != nil)
        #expect(rig.now.motion > 0.6)
    }
}

/// Another motion manager in the app may change how fast samples arrive.
@Suite struct DeliveryRate {
    @Test(arguments: [(1, 2), (2, 1)]) func followsALastingChange(before: Int, after: Int) throws {
        var rig = Rig(seed: 90)
        rig.rateDivider = before
        rig.run(9)
        #expect(rig.now.phase == .listening && abs(rig.pipeline.motionRate * Double(before) - 100) < 3)
        rig.rateDivider = after
        rig.run(3)
        #expect(abs(rig.pipeline.motionRate * Double(after) - 100) < 3)
        guard case .calibrating = rig.now.phase else { Issue.record("quiet must be learned again: \(rig.now.phase)"); return }
        rig.run(7)
        #expect(rig.now.phase == .listening && !rig.now.isNoisierThanCalibrated && rig.now.impulses.isEmpty)
        rig.wall.steps(from: rig.time + 1, count: 9, cadence: 1.9, vibration: 0.01)
        rig.run(6.2)
        #expect(rig.now.impulses.count >= 8 && rig.now.train?.cadence != nil)
    }

    @Test func aShortHiccupChangesNothing() {
        var rig = calibrated(seed: 91)
        rig.rateDivider = 2; rig.run(0.9); rig.rateDivider = 1
        var phases = 0
        rig.run(6) { if $0.phase != .listening { phases += 1 } }
        #expect(phases == 0 && abs(rig.pipeline.motionRate - 100) < 3)
    }

    /// 25 Hz cannot carry a knock and 5 Hz never fills a filter. Neither may read as a quiet wall.
    @Test(arguments: [4, 20]) func tooFewSamplesIsNotQuiet(divider: Int) {
        var rig = calibrated(seed: 92)
        rig.rateDivider = divider
        rig.run(5)
        #expect(rig.now.phase == .tooSlow && rig.now.confidence == 0 && rig.now.quietConfidence == 0)
        rig.rateDivider = 1
        rig.run(12)
        #expect(rig.now.phase == .listening)

        var fresh = Rig(seed: 93)
        fresh.rateDivider = divider
        fresh.run(6)
        #expect(fresh.now.phase == .tooSlow)
    }
}

@Suite struct Disturbance {
    /// A hand takes the phone: bumps, turning at 0.3-1 rad/s and a new angle.
    static func hand(from start: Double, to end: Double) -> (Double) -> (SIMD3<Double>, SIMD3<Double>) {
        { t in
            guard t > start else { return (.zero, .zero) }
            let e = min(t, end) - start
            let tilt = 0.3 * min(1, e / (end - start))
            let lean = SIMD3(0.98 * sin(tilt), 0.98 * (1 - cos(tilt)), 0)
            guard t < end else { return (lean, .zero) }
            let bump = e < 0.2 ? 0.06 * exp(-e / 0.03) * sin(2 * .pi * 25 * e) : 0
            let ramp = min(1, e / 0.15)
            return (lean + SIMD3(0.05 * sin(9 * t), bump, 0.04 * sin(31 * t)) * ramp,
                    SIMD3(0.6 * sin(5 * t), 0.4 * cos(7 * t), 0.3) * ramp)
        }
    }

    @Test(arguments: 1...5) func movingThePhonePausesAndLeavesNoSteps(seed: Int) {
        var rig = calibrated(seed: UInt64(40 + seed))
        rig.shake = Self.hand(from: rig.time + 1, to: rig.time + 5)
        var handled = 0, scores: [Double] = []
        rig.run(6) { s in if s.phase == .handled { handled += 1; scores.append(s.motion) } }
        #expect(handled > 35)
        #expect(scores.allSatisfy { $0 == 0 })
        #expect(rig.now.impulses.isEmpty)
        #expect(rig.now.trace.contains { $0.handled })
        rig.run(2)
        guard case .calibrating = rig.now.phase else { Issue.record("moved phone must learn quiet again: \(rig.now.phase)"); return }
        rig.run(6)
        #expect(rig.now.phase == .listening && rig.now.impulses.isEmpty)
    }

    /// A strong impact shakes the phone briefly. That is the signal, not handling.
    @Test func hardThumpIsNotHandling() {
        var rig = calibrated(seed: 46)
        let hit = rig.time + 1
        rig.wall.thumps = [.init(time: hit, vibration: 0.15, sound: 0.3)]
        rig.shake = { t in t > hit && t < hit + 0.1 ? (.zero, SIMD3(0.3, 0, 0)) : (.zero, .zero) }
        rig.run(2.5)
        #expect(rig.now.phase == .listening && rig.now.impulses.count == 1)
    }

    @Test func slowSlideIsNoticed() {
        var rig = calibrated(seed: 47)
        let start = rig.time
        rig.shake = { t in (SIMD3(0.98 * sin(min(0.09, 0.02 * (t - start))), 0, 0), .zero) }
        var seen = false
        rig.run(6) { if $0.phase == .handled { seen = true } }
        #expect(seen)
    }

    @Test func gapMakesNoStepsAndIsReported() {
        var rig = calibrated(seed: 48)
        rig.run(3, motion: false, sound: false)
        #expect(rig.now.phase == .noData && rig.now.motion == 0)
        rig.wall.thumps = []
        rig.run(10)
        #expect(rig.now.phase == .listening && rig.now.impulses.isEmpty)
        // The hole stays visible as a hole.
        #expect(rig.now.trace.contains { $0.vibration == nil })
    }

    @Test func droppedAndLateSamples() throws {
        var rig = Rig(seed: 49)
        rig.rateDivider = 2 // 50 Hz delivery
        rig.timestampJitter = 0.002
        rig.run(9)
        rig.wall.steps(from: rig.time + 1, count: 9, cadence: 1.9, vibration: 0.01)
        rig.run(2, motion: true); rig.run(0.3, motion: false); rig.run(4)
        #expect(rig.now.phase == .listening)
        #expect(rig.now.impulses.allSatisfy { i in rig.wall.thumps.contains { abs($0.time - i.time) < 0.06 } })
        #expect(rig.now.impulses.count >= 7)
    }
}

@Suite struct Sounds {
    @Test func everyAllowedClassExistsInApplesClassifier() throws {
        let known = try Set(SNClassifySoundRequest(classifierIdentifier: .version1).knownClassifications)
        for sound in HouseholdSound.allCases { #expect(known.contains(sound.rawValue), "\(sound.rawValue)") }
    }

    @Test func speechAndTheRestHaveNoPlaceHere() throws {
        let allowed: Set = ["cat", "cat_meow", "cat_purr", "dog", "dog_bark", "dog_bow_wow", "dog_growl", "dog_howl", "dog_whimper",
                            "person_walking", "person_running", "door", "door_slam", "door_sliding", "door_bell", "knock", "thump_thud",
                            "glass_breaking", "glass_clink", "alarm_clock", "smoke_detector", "snoring"]
        #expect(Set(HouseholdSound.allCases.map(\.rawValue)) == allowed)
        for id in try SNClassifySoundRequest(classifierIdentifier: .version1).knownClassifications where !allowed.contains(id) {
            #expect(HouseholdSound(rawValue: id) == nil)
        }
        // The caller is asked about allowed classes only, so a speech score is never read.
        var asked: Set<String> = []
        #expect(HouseholdSound.recognised { asked.insert($0.rawValue); return nil }.isEmpty)
        #expect(asked == allowed)
    }

    @Test func specificNameWinsAndWeakScoresAreDropped() {
        #expect(HouseholdSound.recognised { [.cat: 0.95, .catMeow: 0.7, .dog: 0.4][$0] } == [.catMeow])
        #expect(HouseholdSound.recognised { [.cat: 0.95, .catMeow: 0.3][$0] } == [.cat])
        #expect(HouseholdSound.recognised { [.dogBark: 0.7, .dogHowl: 0.9][$0] } == [.dogHowl])
        #expect(HouseholdSound.recognised { _ in 0.59 }.isEmpty)
    }

    @Test func logMergesRepeatsAndStaysShort() {
        var log = HouseholdSoundLog()
        let t = Date(timeIntervalSinceReferenceDate: 0)
        log.add(.dogBark, at: t); log.add(.knock, at: t + 5); log.add(.dogBark, at: t + 10)
        #expect(log.entries.map(\.sound) == [.dogBark, .knock])
        #expect(log.entries[0].first == t && log.entries[0].last == t + 10)
        #expect(log.latest(within: 5, of: t + 12) == .dogBark && log.latest(within: 5, of: t + 30) == nil)
        for i in 0..<60 { log.add(.dogBark, at: t + 100 + Double(i) * 20) }
        #expect(log.entries.count == 20)
    }

    @Test func wording() {
        var rig = calibrated(seed: 60)
        #expect(ContactWording.detail(rig.now) == "Darbe algılanmadı")
        rig.wall.steps(from: rig.time + 1, count: 8, cadence: 1.9, jitter: 0.01)
        rig.run(5.8)
        let text = ContactWording.detail(rig.now, sound: .dogBark)
        #expect(text.hasPrefix("8 darbe, ritim 1,9 Hz") && text.hasSuffix("köpek havlaması (ses)"), "\(text)")
    }
}
