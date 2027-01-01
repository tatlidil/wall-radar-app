import Foundation
import Testing
@testable import SonarCore

// All signals come from RoomSimulator: a reverberant room, broadband noise, speech-band sound and an unknown
// speaker-to-microphone latency. They prove the algorithm. They say nothing about the reach of a real iPhone.

private struct Rig {
    let spec: ChirpSpec
    let sim: RoomSimulator
    let processor: SonarProcessor
    var readings: [SonarReading] = []

    init(rate: Double = 48_000, seed: UInt64 = 1) throws {
        spec = try #require(ChirpSpec(sampleRate: rate))
        sim = RoomSimulator(spec: spec, seed: seed)
        processor = try SonarProcessor(spec: spec)
    }

    mutating func run(_ seconds: Double, chunk: Int = 4800) {
        let end = sim.position + Int64(seconds * spec.sampleRate)
        while sim.position < end {
            let at = sim.position
            readings += processor.process(sim.render(chunk), sampleTime: at)
        }
    }

    func targets(from: Double = 0, to: Double = .infinity) -> [(time: Double, target: SonarTarget)] {
        readings.compactMap { r in r.time >= from && r.time < to ? r.target.map { (r.time, $0) } : nil }
    }
    func readings(from: Double, to: Double = .infinity) -> [SonarReading] { readings.filter { $0.time >= from && $0.time < to } }
}

private func median(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.sorted()[v.count / 2] }

/// Walks from a to b between t0 and t1, and is absent outside that time.
private func walk(from a: Double, to b: Double, at t0: Double, until t1: Double) -> (Double) -> Double? {
    { t in t < t0 || t > t1 ? nil : a + (b - a) * (t - t0) / (t1 - t0) }
}

@Suite struct Chirp {
    @Test(arguments: [44_100.0, 48_000, 96_000]) func fitsHardwareRates(rate: Double) throws {
        let s = try #require(ChirpSpec(sampleRate: rate))
        #expect(s.unambiguousRange > 6.3)
        #expect((0.030...0.050).contains(s.frameDuration))
        #expect(s.period % s.gridStride == 0)
        #expect(s.waveform.allSatisfy { abs($0) <= 1 })
    }

    @Test func refusesRatesThatCannotCarryTheBand() {
        #expect(ChirpSpec(sampleRate: 16_000) == nil)
        #expect(ChirpSpec(sampleRate: 24_000) == nil)
    }

    @Test func staysOutOfTheAudibleBand() throws {
        let s = try #require(ChirpSpec(sampleRate: 48_000))
        let w = s.waveform
        func power(_ f: Double) -> Double {
            var re = 0.0, im = 0.0
            for (i, v) in w.enumerated() {
                let a = 2 * Double.pi * f * Double(i) / 48_000
                re += Double(v) * cos(a); im += Double(v) * sin(a)
            }
            return re * re + im * im
        }
        let inBand = power(18_750)
        for f in stride(from: 1_000.0, through: 16_000, by: 500) {
            #expect(10 * log10(power(f) / inBand) < -45, "\(f) Hz")
        }
    }
}

@Suite struct QuietRoom {
    @Test(arguments: UInt64(1)...6) func reportsNothing(seed: UInt64) throws {
        var rig = try Rig(seed: seed)
        rig.run(24)
        #expect(rig.targets().isEmpty)
        #expect(rig.readings.last?.status == .measuring)
        #expect(rig.readings.last?.calibrationDisturbed == false)
        #expect(rig.readings(from: 8).allSatisfy { $0.motion < 0.5 && $0.confidence > 0.7 })
    }

    @Test func calibratesBeforeMeasuring() throws {
        var rig = try Rig()
        rig.run(8)
        let first = try #require(rig.readings.firstIndex { $0.status == .measuring })
        let progress = rig.readings[..<first].compactMap { r -> Double? in if case .calibrating(let p) = r.status { p } else { nil } }
        #expect(progress.count > 20)
        #expect(progress == progress.sorted())
        #expect(rig.readings[first].time > 4)
    }

    @Test func publishesAtMostTenPerSecond() throws {
        for rate in [44_100.0, 48_000] {
            var rig = try Rig(rate: rate)
            rig.run(5)
            for (a, b) in zip(rig.readings, rig.readings.dropFirst()) { #expect(b.time - a.time >= 0.1) }
            #expect(rig.readings.count > 30)
        }
    }

    @Test func swayingCurtainIsLearnedAsNormal() throws {
        var rig = try Rig()
        rig.sim.curtainSwing = 0.004
        rig.run(25)
        #expect(rig.targets().isEmpty)
    }

    @Test func clicksAndKeysAreNotATarget() throws {
        for seed in UInt64(1)...4 {
            var rig = try Rig(seed: seed)
            rig.run(8)
            rig.sim.clicksPerSecond = 6; rig.sim.clickLevel = 0.05
            rig.run(12)
            #expect(rig.targets().isEmpty, "seed \(seed)")
        }
    }

    @Test func loudSpeechNeitherTriggersNorBlinds() throws {
        var rig = try Rig()
        rig.sim.lowFrequencySound = 0.1 // as loud as the chirp itself
        rig.run(20)
        #expect(rig.targets().isEmpty)
        #expect(rig.readings(from: 7).allSatisfy { $0.status == .measuring && !$0.profile.isEmpty })
    }

    @Test func risingNoiseIsNotATargetAndLowersConfidence() throws {
        var rig = try Rig()
        rig.run(8)
        rig.sim.noise *= 5
        rig.run(8)
        #expect(rig.targets().isEmpty)
        let last = try #require(rig.readings.last)
        #expect(last.noiseRiseDB > 8)
        #expect(last.confidence < 0.75)
    }
}

@Suite struct MovingPerson {
    @Test(arguments: [(4.5, 1.2, 0.8), (1.2, 4.0, 0.7), (4.0, 1.0, 0.229), (3.0, 1.5, 0.4)])
    func distanceAndSpeed(from a: Double, to b: Double, speed: Double) throws {
        // 0.229 m/s moves exactly half a wavelength per chirp, the blind speed of a plain two-pulse canceller.
        let t1 = 8 + abs(b - a) / speed
        var rig = try Rig()
        let path = walk(from: a, to: b, at: 8, until: t1)
        rig.sim.movers = [.init(range: path)]
        rig.run(t1 + 1)
        #expect(rig.targets(to: 8).isEmpty)
        let seen = rig.targets(from: 9.5, to: t1 - 0.1)
        #expect(Double(seen.count) > 0.85 * Double(rig.readings(from: 9.5, to: t1 - 0.1).count))
        let errors = seen.compactMap { s in path(s.time).map { abs(s.target.range - $0) } }
        #expect(median(errors) < 0.15)
        #expect((errors.max() ?? 9) < 0.5)
        let v = median(seen.compactMap(\.target.speed))
        #expect(abs(v - (a > b ? speed : -speed)) < 0.12, "speed \(v)")
    }

    @Test(arguments: [(5.0, 1.0), (1.0, 5.0)]) func dopplerAndDelayDoNotBiasTheDistance(a: Double, b: Double) throws {
        // Fast walk, a single rigid reflector, nothing else to blur the answer.
        var rig = try Rig()
        let path = walk(from: a, to: b, at: 8, until: 10.7)
        rig.sim.movers = [.init(strength: 0.15, limbSwing: 0, reverberant: false, range: path)]
        rig.run(11)
        let signed = rig.targets(from: 9, to: 10.6).compactMap { s in path(s.time).map { s.target.range - $0 } }
        #expect(signed.count > 8)
        // Uncorrected it is 12 to 14 cm. A few cm remain because nearer periods weigh more in the average.
        #expect(abs(median(signed)) < 0.05, "bias \(median(signed))")
    }

    @Test func movingInPlaceHasNoDirection() throws {
        var rig = try Rig()
        rig.sim.movers = [.init { t in t < 8 ? nil : 2.5 + 0.03 * sin(2 * .pi * 0.7 * t) }]
        rig.run(16)
        let seen = rig.targets(from: 10)
        #expect(seen.count > 35)
        #expect(abs(median(seen.map(\.target.range)) - 2.5) < 0.2)
        #expect(abs(median(seen.compactMap(\.target.speed))) < SonarTarget.walkingSpeed)
    }

    @Test func somebodyWhoStopsOrLeavesDisappears() throws {
        var rig = try Rig()
        // Walks in, freezes completely for five seconds, then is gone.
        rig.sim.movers = [.init(limbSwing: 0) { t in t < 8 || t > 16 ? nil : t < 11 ? 4 - (t - 8) * 0.7 : 1.9 }]
        rig.run(20)
        #expect(!rig.targets(from: 9, to: 11).isEmpty)
        #expect(rig.targets(from: 13, to: 16).isEmpty)
        #expect(rig.targets(from: 18).isEmpty)
    }

    @Test func profilePeaksAtTheRightRow() throws {
        var rig = try Rig()
        rig.sim.movers = [.init { t in t < 8 ? nil : 3.0 + 0.02 * sin(9 * t) }]
        rig.run(12)
        let r = try #require(rig.readings.last)
        #expect(r.profile.count == rig.processor.settings.rows)
        let row = try #require(r.profile.indices.max { r.profile[$0] < r.profile[$1] })
        let span = rig.processor.displayedRange
        let metres = span.lowerBound + (Double(row) + 0.5) / Double(r.profile.count) * (span.upperBound - span.lowerBound)
        #expect(abs(metres - 3.0) < 0.25)
        #expect(r.motion > 0.5)
    }

    @Test func worksAt44100() throws {
        var rig = try Rig(rate: 44_100)
        let path = walk(from: 4, to: 1.5, at: 8, until: 12)
        rig.sim.movers = [.init(range: path)]
        rig.run(12)
        let errors = rig.targets(from: 9.5).compactMap { s in path(s.time).map { abs(s.target.range - $0) } }
        #expect(errors.count > 10)
        #expect(median(errors) < 0.15)
    }

    /// Below the noise it must stay silent rather than guess.
    @Test func inaudibleEchoIsNotReported() throws {
        var rig = try Rig()
        rig.sim.movers = [.init(strength: 0.0001, range: walk(from: 5.5, to: 4, at: 8, until: 14))]
        rig.run(14)
        #expect(rig.targets().isEmpty)
    }
}

@Suite struct Disturbances {
    @Test func clockDriftAloneIsQuietAndDoesNotShiftDistance() throws {
        var rig = try Rig()
        rig.sim.clockErrorPPM = 40
        let path = walk(from: 4, to: 1.5, at: 14, until: 18)
        rig.sim.movers = [.init(range: path)]
        rig.run(18)
        #expect(rig.targets(to: 14).isEmpty)
        let errors = rig.targets(from: 15.5).compactMap { s in path(s.time).map { abs(s.target.range - $0) } }
        #expect(errors.count > 10)
        #expect(median(errors) < 0.15)
    }

    @Test func volumeButtonsAreNotMovement() throws {
        var rig = try Rig()
        rig.sim.volume = { t in t < 10 ? 1 : t < 12 ? 0.6 : t < 14 ? 0.35 : t < 16 ? 0.7 : 1.4 }
        let path = walk(from: 3.5, to: 1.2, at: 18, until: 22)
        rig.sim.movers = [.init(range: path)]
        rig.run(22)
        #expect(rig.targets(to: 18).isEmpty)
        let errors = rig.targets(from: 19.5).compactMap { s in path(s.time).map { abs(s.target.range - $0) } }
        #expect(errors.count > 10)
        #expect(median(errors) < 0.15)
    }

    @Test func rapidlyChangingVolumeIsReportedAsUnstable() throws {
        var rig = try Rig()
        rig.sim.volume = { t in t < 8 ? 1 : 1 + 0.5 * sin(2 * .pi * 3 * t) }
        rig.run(12)
        #expect(rig.targets().isEmpty)
        #expect(rig.readings(from: 10).contains { $0.status == .unstable })
    }

    @Test func bufferDropsAreBridged() throws {
        var rig = try Rig()
        let path = walk(from: 4.5, to: 1.0, at: 8, until: 15)
        rig.sim.movers = [.init(range: path)]
        var k = 0
        while rig.sim.position < 48_000 * 15 {
            // Irregular buffers, and every 14th one lost.
            rig.run(0.05, chunk: [4096, 5120, 4410, 4800][k % 4])
            k += 1
            if k % 14 == 0 { rig.sim.skip(4800 + k * 7) }
        }
        #expect(rig.targets(to: 8).isEmpty)
        let errors = rig.targets(from: 9.5).compactMap { s in path(s.time).map { abs(s.target.range - $0) } }
        #expect(errors.count > 25)
        #expect(median(errors) < 0.15)
        #expect(abs((rig.readings.last?.time ?? 0) - 15) < 0.3)
    }

    @Test func playbackGlitchRelocksWithoutAFalseTarget() throws {
        var rig = try Rig()
        rig.sim.playbackSlips = [(10, 512), (13, 901.3)]
        let path = walk(from: 4, to: 1.5, at: 17, until: 21)
        rig.sim.movers = [.init(range: path)]
        rig.run(21)
        #expect(rig.targets(to: 17).isEmpty)
        #expect(rig.readings(from: 10, to: 11.5).contains { $0.status.isBlind })
        let errors = rig.targets(from: 18.5).compactMap { s in path(s.time).map { abs(s.target.range - $0) } }
        #expect(errors.count > 10)
        #expect(median(errors) < 0.15)
    }

    @Test func somebodyWithJinglingKeysIsStillFollowed() throws {
        var rig = try Rig()
        let path = walk(from: 4.2, to: 1.2, at: 8, until: 13)
        rig.sim.movers = [.init(range: path)]
        rig.run(8)
        rig.sim.clicksPerSecond = 4; rig.sim.clickLevel = 0.03
        rig.run(5)
        let seen = rig.targets(from: 9.5)
        #expect(Double(seen.count) > 0.6 * Double(rig.readings(from: 9.5).count))
        #expect(median(seen.compactMap { s in path(s.time).map { abs(s.target.range - $0) } }) < 0.15)
    }

    @Test func clippingBlindsInsteadOfGuessing() throws {
        var rig = try Rig()
        rig.run(8)
        rig.sim.clipLevel = 0.985
        rig.sim.lowFrequencySound = 1.5
        rig.run(4)
        #expect(rig.targets().isEmpty)
        #expect(rig.readings.last?.status == .clipping)
        rig.sim.lowFrequencySound = 0.02
        rig.run(4)
        #expect(rig.readings.last?.status == .measuring)
        #expect(rig.targets().isEmpty)
    }

    @Test func silentSpeakerIsReported() throws {
        var rig = try Rig()
        rig.sim.volume = { t in t > 8 ? 0 : 1 }
        rig.run(8)
        #expect(rig.readings.last?.status == .measuring)
        rig.run(4)
        #expect(rig.readings.last?.status == .directPathLost)
        #expect(rig.targets().isEmpty)

        var never = try Rig()
        never.sim.directLevel = 0
        never.run(6)
        #expect(never.readings.allSatisfy { $0.status.isBlind })
        #expect(never.readings.last?.status == .directPathLost)
    }

    @Test func movingThePhoneBlindsThenRecalibrates() throws {
        var rig = try Rig()
        // Slides 30 cm between 8 s and 11 s, then stays in the new place.
        rig.sim.phoneShift = { t in t < 8 ? 0 : t > 11 ? 0.3 : 0.1 * (t - 8) }
        rig.run(8)
        rig.processor.phoneMoving = true
        rig.run(3.6)
        #expect(rig.readings(from: 8.1).allSatisfy { $0.status == .phoneMoving })
        rig.processor.phoneMoving = false
        rig.run(9)
        #expect(rig.targets().isEmpty)
        #expect(rig.readings.contains { r in if case .calibrating = r.status { r.time > 12 } else { false } })
        #expect(rig.readings.last?.status == .measuring)
    }

    @Test func aShortNudgeKeepsTheCalibration() throws {
        var rig = try Rig()
        rig.run(8)
        rig.processor.phoneMoving = true; rig.run(0.7); rig.processor.phoneMoving = false
        rig.run(3)
        #expect(!rig.readings(from: 8.8).contains { r in if case .calibrating = r.status { true } else { false } })
        #expect(rig.readings.last?.status == .measuring)
        #expect(rig.targets().isEmpty)
    }

    /// Shows the flag matters: the same slide without it does look like movement.
    @Test func withoutTheFlagASlidingPhoneLooksLikeMovement() throws {
        var rig = try Rig()
        rig.sim.phoneShift = { t in t < 8 ? 0 : 0.1 * (t - 8) }
        rig.run(12)
        #expect(!rig.targets().isEmpty)
    }

    @Test func somebodyWalkingDuringCalibration() throws {
        var rig = try Rig()
        rig.sim.movers = [.init { t in 2.5 + 1.3 * sin(2 * .pi * t / 7) }]
        rig.run(24)
        let done = try #require(rig.readings.first { $0.status == .measuring })
        #expect(done.calibrationDisturbed)
        #expect(done.confidence < 0.5)
        let after = rig.targets(from: done.time + 1)
        #expect(Double(after.count) > 0.5 * Double(rig.readings(from: done.time + 1).count))
        #expect(median(after.map { abs($0.target.range - (2.5 + 1.3 * sin(2 * .pi * $0.time / 7))) }) < 0.25)
    }
}

@Suite struct Loudness {
    private static let pacing: @Sendable (Double) -> Double? = { t in t < 8 ? nil : 3 + 0.8 * sin(2 * .pi * (t - 8) / 5) }

    /// Share of readings after `from` with a target near the walker, for a faint echo and a chirp near the noise.
    private func seen(from: Double, volume: @escaping (Double) -> Double) throws -> Double {
        var rig = try Rig()
        rig.sim.directLevel = 0.02
        rig.sim.volume = volume
        rig.sim.movers = [.init(strength: 0.012, range: Self.pacing)]
        rig.run(24)
        let near = rig.targets(from: from).filter { s in Self.pacing(s.time).map { abs($0 - s.target.range) < 0.4 } ?? false }
        return Double(near.count) / Double(rig.readings(from: from).count)
    }

    @Test func turningTheChirpUpAfterCalibrationReachesFarther() throws {
        #expect(try seen(from: 13) { _ in 1 } < 0.1)
        #expect(try seen(from: 13) { _ in 6.25 } > 0.95)
        // As good as if it had been that loud from the start: at once, and in the engine's 0.6 s ramp.
        #expect(try seen(from: 13) { $0 < 10 ? 1 : 6.25 } > 0.95)
        #expect(try seen(from: 14) { 1 + 5.25 * min(max(($0 - 10) / 0.6, 0), 1) } > 0.95)
    }

    @Test func turningItUpWhileLearningDoesNotSpoilTheQuietLevel() throws {
        #expect(try seen(from: 14) { $0 < 3 ? 1 : 6.25 } > 0.95)
    }

    /// The quiet level follows the room slowly; the loudness must still work on what it has become.
    @Test func turningItUpAfterTheRoomGotNoisier() throws {
        var rig = try Rig()
        rig.sim.directLevel = 0.02
        rig.run(8)
        rig.sim.noise *= 2
        rig.sim.volume = { t in t < 45 ? 1 : 6.25 }
        rig.sim.movers = [.init(strength: 0.024, range: { t in t < 45 ? nil : Self.pacing(t) })]
        rig.run(50)
        #expect(Double(rig.targets(from: 48).count) > 0.9 * Double(rig.readings(from: 48).count))
    }

    @Test(arguments: UInt64(1)...4) func upAndDownAgainKeepsAnEmptyRoomQuiet(seed: UInt64) throws {
        var rig = try Rig(seed: seed)
        rig.sim.directLevel = 0.02
        rig.sim.volume = { t in t < 10 ? 1 : t < 20 ? 6.25 : 1 }
        rig.run(30)
        #expect(rig.targets().isEmpty)
        #expect(rig.readings(from: 13, to: 20).allSatisfy { $0.louderThanCalibrated && $0.confidence > 0.9 })
        // Back at the loudness of the calibration nothing has got worse.
        #expect(rig.readings(from: 23).allSatisfy { !$0.louderThanCalibrated && $0.confidence > 0.9 })
    }

    /// A curtain that was drowned in noise at calibration is heard once the chirp is louder. It moves, so it may be
    /// shown, but it must not become a certain result.
    @Test(arguments: UInt64(1)...4) func newlyAudibleCurtainIsOnlyAHint(seed: UInt64) throws {
        var rig = try Rig(seed: seed)
        rig.sim.directLevel = 0.02
        rig.sim.curtainSwing = 0.004
        rig.sim.volume = { t in t < 10 ? 1 : 6.25 }
        rig.run(25)
        #expect(rig.targets().allSatisfy { abs($0.target.range - 3.3) < 0.6 })
        #expect(rig.readings.allSatisfy { $0.target == nil || $0.confidence <= 0.5 })
        rig.processor.recalibrate()
        rig.run(12)
        #expect(rig.targets(from: 32).isEmpty)
        #expect(rig.readings.last?.louderThanCalibrated == false)
    }

    @Test func somebodyCrossingTheRoomIsCertainAfterTurningItUp() throws {
        var rig = try Rig()
        rig.sim.directLevel = 0.02
        rig.sim.volume = { t in t < 10 ? 1 : 6.25 }
        rig.sim.movers = [.init(range: walk(from: 5, to: 1.5, at: 14, until: 19))]
        rig.run(19)
        #expect(rig.readings(from: 17).allSatisfy { $0.target != nil && $0.confidence > 0.9 })
    }

    @Test func newNoiseIsNotMistakenForAQuieterChirp() throws {
        var rig = try Rig()
        rig.run(8)
        rig.sim.noise *= 5
        rig.sim.volume = { _ in 0.8 }
        rig.run(8)
        let last = try #require(rig.readings.last)
        #expect(last.noiseRiseDB > 7 && last.confidence < 0.8)
        #expect(rig.targets().isEmpty)
    }
}

@Suite struct FarAway {
    /// Somebody down a corridor must not be shown a metre or two away.
    @Test(arguments: [(9.0, 7.6, 0.1), (9.0, 7.6, 0.2), (8.6, 7.8, 0.2), (13.0, 7.0, 0.2)])
    func isNotFoldedToAShortDistance(from a: Double, to b: Double, strength: Double) throws {
        var rig = try Rig()
        rig.sim.movers = [.init(strength: strength, range: walk(from: a, to: b, at: 8, until: 14))]
        rig.run(14)
        #expect(rig.targets().isEmpty)
    }

    @Test func isShownOnceItComesIntoReach() throws {
        var rig = try Rig()
        let path = walk(from: 9, to: 2, at: 8, until: 17)
        rig.sim.movers = [.init(range: path)]
        rig.run(17)
        #expect(rig.targets().allSatisfy { s in path(s.time).map { abs($0 - s.target.range) < 0.5 } ?? false })
        #expect(rig.targets(from: 14).count > 15)
    }
}

@Suite struct Parts {
    /// No permission, no sensor or a sensor that fell silent: never taken for a phone at rest.
    @Test func silentMotionSensorIsNotStillness() {
        var m = StillnessMonitor(startedAt: 100)
        #expect(m.isKnown(at: 101) && !m.isKnown(at: 102.5))
        #expect(m.sample(time: 103, acceleration: 0, rotation: 0) == false)
        #expect(m.sample(time: 103.02, acceleration: 0, rotation: 0) == nil)
        #expect(m.sample(time: 103.04, acceleration: 0.2, rotation: 0) == true)
        #expect(m.isKnown(at: 104) && !m.isKnown(at: 106))
        // After a silence the state is told again, even if it is the same one.
        #expect(m.sample(time: 107, acceleration: 0.2, rotation: 0) == true)
    }

    @Test func withoutTheMotionSensorAnEchoIsOnlyAHint() {
        let r = SonarReading(time: 0, status: .measuring, target: .init(range: 2, speed: 0.6), motion: 0.9, confidence: 0.95, reach: 5)
        let sure = r.evidence(at: 1, knowsStillness: true, simulated: false), unsure = r.evidence(at: 1, knowsStillness: false, simulated: false)
        #expect(sure.confidence == 0.95 && unsure.confidence == 0.5)
        #expect(unsure.motion == 0.9 && unsure.range == 2 && unsure.quietConfidence == 0.95)
    }

    @Test func stillnessHoldsAndReleases() {
        var s = PhoneStillness()
        let samples = [(0.0, 0.004, 0.01), (1, 0.004, 0.2), (1.5, 0.004, 0.01), (1.7, 0.004, 0.01), (2, 0.1, 0)]
        let moving = samples.map { s.update(time: $0.0, acceleration: $0.1, rotation: $0.2) }
        #expect(moving == [false, true, true, false, true])
    }

    @Test func trackerNeedsRepeatedAgreement() {
        var t = RangeTracker(velocityCoupling: 0)
        for (k, z) in [1.0, nil, 4.0, nil, nil, 2.0, nil, 5.0, nil, nil].enumerated() {
            t.update(time: Double(k) * 0.04, measured: z)
            #expect(t.target == nil)
        }
        t.reset()
        for k in 0..<10 { t.update(time: 1 + Double(k) * 0.04, measured: 2) }
        #expect(t.target != nil)
        #expect(t.target?.speed == nil)
        for k in 10..<40 { t.update(time: 1 + Double(k) * 0.04, measured: nil) }
        #expect(t.target == nil)
    }

    @Test func turkishText() {
        func r(_ t: SonarTarget?) -> SonarReading { SonarReading(time: 0, status: .measuring, target: t) }
        #expect(SonarText.detail(r(nil)) == "Hareket yok")
        #expect(SonarText.detail(r(.init(range: 2.31, speed: 0.62))) == "2,3 m, yaklaşıyor 0,6\u{00A0}m/sn")
        #expect(SonarText.detail(r(.init(range: 2.31, speed: -0.62))) == "2,3 m, uzaklaşıyor 0,6\u{00A0}m/sn")
        #expect(SonarText.detail(r(.init(range: 1, speed: 0.05))) == "1,0 m, yerinde hareket")
        #expect(SonarText.detail(r(.init(range: 1, speed: nil))).contains("belli değil"))
        #expect(SonarText.pauseReason(.phoneMoving) != nil)
        #expect(SonarText.pauseReason(.measuring) == nil)
    }
}
