import Foundation
import RadarKit
import Testing
@testable import SonarCore

/// Share of readings with a target near somebody who paces around `distance`, and the reach the processor claims meanwhile.
private func trial(_ distance: Double?, direct: Double, noise: Double, strength: Double = SonarProcessor.personEcho, seeds: ClosedRange<UInt64> = 1...4) throws -> (found: Double, reach: Double, silence: Double) {
    var found = 0, all = 0, reach: [Double] = [], silence = 0.0
    for seed in seeds {
        let spec = try #require(ChirpSpec(sampleRate: 48_000)), sim = RoomSimulator(spec: spec, seed: seed), p = try SonarProcessor(spec: spec)
        sim.directLevel = direct; sim.noise = noise
        if let distance { sim.movers = [.init(strength: strength) { t in t < 8 ? nil : distance + 0.35 * sin(2 * .pi * (t - 8) / 4) }] }
        while sim.position < 48_000 * 18 {
            let at = sim.position
            for r in p.process(sim.render(4800), sampleTime: at) where r.time > 9.5 {
                all += 1
                if let t = r.target, let distance, abs(t.range - distance) < 0.8 { found += 1 } else {
                    silence = max(silence, r.evidence(at: 0, knowsStillness: true, simulated: false).quietConfidence ?? 0)
                }
                if let x = r.reach { reach.append(x) }
            }
        }
    }
    return (Double(found) / Double(all), reach.sorted()[reach.count / 2], silence)
}

@Suite struct Reach {
    @Test(arguments: [(0.02, 0.0004), (0.1, 0.0004), (0.1, 0.0001), (0.3, 0.0004), (0.05, 0.0002)])
    func isWhereAPersonIsStillFound(direct: Double, noise: Double) throws {
        let claimed = try trial(nil, direct: direct, noise: noise).reach
        let inside = try trial(max(claimed, 0.75), direct: direct, noise: noise), outside = try trial(claimed + 2, direct: direct, noise: noise)
        print("level \(direct), noise \(noise): claims \(claimed) m; found there \(Int(inside.found * 100)) %, 2 m farther \(Int(outside.found * 100)) %")
        #expect(claimed > 0)
        #expect(inside.found >= 0.8)
        #expect(outside.found <= 0.2)
        #expect(abs(outside.reach - claimed) <= 0.5)
    }

    /// The audit's case: somebody 3 m away, and the screen said "Hareket yok" with full confidence.
    @Test func silenceBeyondTheReachDoesNotMakeAHomeQuiet() throws {
        let t = try trial(3.5, direct: 0.1, noise: 0.0004)
        #expect(t.found < 0.1)
        #expect(t.silence < 0.25)
        func status(reach: Double?) -> HomeStatus {
            var fusion = FusionEngine()
            let quiet = SonarReading(time: 0, status: .measuring, motion: 0.05, confidence: 1, reach: reach)
            fusion.setState(.sonar, .running)
            for k in 0..<200 { fusion.ingest(quiet.evidence(at: Double(k) * 0.1, knowsStillness: true, simulated: false), at: Double(k) * 0.1); _ = fusion.evaluate(at: Double(k) * 0.1) }
            return fusion.evaluate(at: 20).status
        }
        #expect(status(reach: 5) == .calm)
        for r in [nil, 0, 1, 2, 3] as [Double?] { #expect(status(reach: r) == .unsure) }
    }

    @Test func followsNoiseLoudnessAndSpeaker() throws {
        func run(speaker: @escaping (Double) -> Double = { _ in 1 }, _ change: (RoomSimulator) -> Void = { _ in }) throws -> [SonarReading] {
            let spec = try #require(ChirpSpec(sampleRate: 48_000)), sim = RoomSimulator(spec: spec, seed: 2, speaker: speaker), p = try SonarProcessor(spec: spec)
            var out: [SonarReading] = []
            while sim.position < 48_000 * 26 {
                if sim.position == 48_000 * 10 { change(sim) }
                let at = sim.position
                out += p.process(sim.render(4800), sampleTime: at)
            }
            return out
        }
        func reach(_ r: [SonarReading], at t: Double) -> Double { r.last { $0.time < t }?.reach ?? -1 }
        let steady = try run()
        #expect(steady.allSatisfy { ($0.reach == nil) == $0.status.isBlind })
        // Half metres that do not flicker.
        let shown = steady.compactMap(\.reach)
        #expect(zip(shown, shown.dropFirst()).filter { $0 != $1 }.count <= 1)
        #expect(shown.allSatisfy { ($0 * 2).rounded() == $0 * 2 })

        let noisy = try run({ $0.noise *= 8 })
        #expect(reach(noisy, at: 14) <= reach(steady, at: 14) - 0.5)
        let loud = try run({ $0.volume = { _ in 5 } })
        #expect(reach(loud, at: 26) >= reach(steady, at: 26) + 1)
        // A speaker that swallows the top of the band.
        let weak = try run(speaker: { f in f < 17_500 ? 1 : 0.1 })
        #expect(reach(weak, at: 26) < reach(steady, at: 26))
    }

    @Test func isZeroWhenNothingCanBeHeard() throws {
        let t = try trial(nil, direct: 0.004, noise: 0.0006)
        #expect(t.reach <= 0.5)
        let none = SonarReading(time: 0, status: .measuring, confidence: 1, reach: 0)
        #expect(none.coverage == 0 && SonarText.detail(none) == "Şu an yakındaki hareketi bile duyamaz")
    }

    /// What the screen gets: equal faces are not drawn again.
    @Test func theScreenOnlyChangesWhenAReaderCanSeeIt() {
        func face(_ range: Double, _ speed: Double?) -> SonarFace { SonarFace(SonarReading(time: 0, status: .measuring, target: .init(range: range, speed: speed), motion: 0.7, reach: 2)) }
        #expect(face(2.31, 0.62) == face(2.28, 0.58))
        #expect(face(2.31, 0.62) != face(2.41, 0.62) && face(2.31, 0.62) != face(2.31, -0.62) && face(2.31, nil) != face(2.31, 0.1))
        #expect(SonarText.movement(face(2.31, 0.62).target!) == "yaklaşıyor 0,6\u{00A0}m/sn")
        // Rounding must not turn moving in place into walking.
        #expect(SonarText.movement(face(2, 0.16).target!) == SonarText.movement(.init(range: 2, speed: 0.16)))
        let quiet = SonarReading(time: 0, status: .measuring, noiseRiseDB: 1, reach: 2)
        var other = quiet; other.time = 5; other.motion = 0.2; other.noiseRiseDB = 3
        #expect(SonarFace(quiet) == SonarFace(other))
        other.noiseRiseDB = 7
        #expect(SonarFace(quiet) != SonarFace(other))
    }

    @Test func isSaidInBothLanguages() {
        func quiet(_ r: Double) -> Phrase { Phrase { SonarText.detail(SonarReading(time: 0, status: .measuring, reach: r)) } }
        #expect(quiet(2) == Phrase("Yaklaşık 2 m içinde hareket yok", "No movement within about 2 m"))
        #expect(quiet(1.5) == Phrase("Yaklaşık 1,5 m içinde hareket yok", "No movement within about 1.5 m"))
        let near = SonarReading(time: 0, status: .measuring, target: .init(range: 2.31, speed: -0.62), reach: 3)
        #expect(Phrase { SonarText.detail(near) }.english == "2.3 m, moving away 0.6\u{00A0}m/s")
        let texts = [SonarStatus.directPathLost, .phoneMoving, .settling, .clipping, .unstable].map { s in Phrase { SonarText.pauseReason(s) ?? "" } }
            + [0, 2.5].map { r in Phrase { SonarText.reach(r) } }
        #expect(texts.allSatisfy { !$0.turkish.isEmpty && !$0.english.isEmpty && $0.turkish != $0.english })
    }
}
