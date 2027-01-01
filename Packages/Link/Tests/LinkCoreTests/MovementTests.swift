import Testing
import Foundation
import simd
import RadarKit
@testable import LinkCore

/// "Moves" or "stands still" is decided in one place, from positions that always jitter a little.
@Suite struct MovementTests {
    static let status = NodeStatus(camera: .running, light: .ok, heat: .normal, position: .local, floor: .found, hasLiDAR: true, analysisRate: 10)

    /// Runs positions through the tracker and gives what the viewer would be told, one entry per image.
    static func run(_ subject: Subject = .person, seconds: Double, rate: Double = 10, sigma: Float = 0.12, missed: Double = 0, seed: UInt64 = 60,
                    method: @escaping (Double) -> Placement.Method = { _ in .depth },
                    _ position: (Double, inout Seeded) -> SIMD2<Float>) -> [(time: Double, evidence: Evidence)] {
        var g = Seeded(seed), tracker = SubjectTracker(), out: [(time: Double, evidence: Evidence)] = []
        for i in 0..<Int(seconds * rate) {
            let t = 1000 + Double(i) / rate, p = position(Double(i) / rate, &g)
            var d = TrackerTests.detection(SIMD3(p.x, 0, p.y), subject, sigma: sigma, height: subject == .cat ? 0.3 : 1.7)
            d.method = method(Double(i) / rate)
            let subjects = tracker.update(Double.random(in: 0..<1, using: &g) < missed ? [] : [d], at: t)
            guard !subjects.isEmpty else { continue }
            var frame = sampleFrame(); frame.time = t; frame.subjects = subjects; frame.unplaced = []
            for e in ViewerReading.evidence(for: frame, status: status, now: t, roomID: nil) { out.append((Double(i) / rate, e)) }
        }
        return out
    }
    static func claimsMotion(_ e: Evidence) -> Bool { e.motionMeasured && e.motion > 0.5 }
    static func claimsStill(_ e: Evidence) -> Bool { e.motionMeasured && e.motion == 0.5 }

    /// signal-6: a sleeping cat must not become motion because its measured position jitters.
    @Test(arguments: [(Float(0.03), Float(0.12), 10.0), (0.06, 0.12, 10), (0.10, 0.12, 10), (0.20, 0.25, 10), (0.03, 0.12, 4), (0.10, 0.12, 4), (0.20, 0.25, 4)])
    func jitterIsNotMotion(jitter: Float, sigma: Float, rate: Double) {
        let all = Self.run(.cat, seconds: 600, rate: rate, sigma: sigma, missed: 0.05) { _, g in SIMD2(1 + g.gauss() * jitter, -2.5 + g.gauss() * jitter) }
        #expect(all.count > 2000)
        // Before: 13 % to all of the images.
        #expect(all.filter { Self.claimsMotion($0.evidence) }.count <= 1)
        #expect(Double(all.filter { Self.claimsStill($0.evidence) }.count) > 0.9 * Double(all.count))
    }

    /// Breathing, swaying and a slowly wandering depth reading: errors that last longer than one image.
    @Test func slowWanderingOfTheMeasurementIsNotMotion() {
        var p = SIMD2<Float>.zero
        let keep: Float = exp(-0.1 / 0.5), size: Float = 0.05
        let all = Self.run(seconds: 600) { _, g in
            p = p * keep + SIMD2(g.gauss(), g.gauss()) * size * (1 - keep * keep).squareRoot()
            return SIMD2(0, -3) + p
        }
        #expect(all.filter { Self.claimsMotion($0.evidence) }.count == 0)
    }

    /// The feet disappear behind a chair: another way of measuring gives a place 40 cm away, and nobody moved.
    @Test func changingTheMethodIsNotMotion() {
        let all = Self.run(seconds: 30, method: { $0.truncatingRemainder(dividingBy: 10) < 5 ? .foot : .head }) { t, g in
            SIMD2(g.gauss() * 0.03, -3 + g.gauss() * 0.03 + (t.truncatingRemainder(dividingBy: 10) < 5 ? 0 : -0.4))
        }
        #expect(all.filter { Self.claimsMotion($0.evidence) }.count == 0)
    }

    @Test(arguments: [(Float(1.2), Float(0.05), Float(0.08)), (0.6, 0.06, 0.12), (0.3, 0.05, 0.12), (1, 0.2, 0.25)])
    func walkingIsMotion(speed: Float, jitter: Float, sigma: Float) {
        // Stands for 5 s, then walks.
        let all = Self.run(seconds: 12, sigma: sigma) { t, g in
            SIMD2(-3 + Float(max(t - 5, 0)) * speed + g.gauss() * jitter, -4 + g.gauss() * jitter)
        }
        let walking = all.filter { $0.time > 5 }
        let first = walking.first { Self.claimsMotion($0.evidence) }?.time ?? .infinity
        #expect(first - 5 < Double(0.5 + 0.6 / speed))
        #expect(walking.filter { $0.time > 8 }.allSatisfy { Self.claimsMotion($0.evidence) })
        #expect(!all.contains { $0.time < 5 && Self.claimsMotion($0.evidence) })
    }

    @Test func someoneWhoComesInWalkingIsNoticedAndNeverCalledStill() {
        let all = Self.run(seconds: 4, sigma: 0.1) { t, g in SIMD2(-2 + Float(t) + g.gauss() * 0.05, -3 + g.gauss() * 0.05) }
        #expect(!all.contains { Self.claimsStill($0.evidence) })
        #expect((all.first { Self.claimsMotion($0.evidence) }?.time ?? .infinity) < 1.2)
    }

    @Test func pacingIsMotionAndStoppingEndsIt() {
        // Four metres there and back at 1 m/s for 24 s, then standing.
        let all = Self.run(seconds: 34) { t, g in
            let s = Float(min(t, 24).truncatingRemainder(dividingBy: 8)), x = s < 4 ? s : 8 - s
            return SIMD2(x - 2 + g.gauss() * 0.04, -3 + g.gauss() * 0.04)
        }
        let pacing = all.filter { $0.time > 1.5 && $0.time < 24 }
        #expect(Double(pacing.filter { Self.claimsMotion($0.evidence) }.count) > 0.85 * Double(pacing.count))
        #expect(all.filter { $0.time > 25.5 }.count { !Self.claimsStill($0.evidence) } <= 3)
        #expect(all.filter { $0.time > 27 }.allSatisfy { Self.claimsStill($0.evidence) })
    }

    /// signal-6 to the end: the home screen, fed twice a second like in the app.
    @Test func aSleepingCatKeepsTheHomeCalmAndAWalkerDoesNot() {
        func statuses(_ all: [(time: Double, evidence: Evidence)]) -> [(HomeStatus, Bool)] {
            var fusion = FusionEngine(), last = -1.0
            fusion.setState(.camera, .running); fusion.setState(.contact, .running)
            return all.compactMap { time, e in
                guard time - last >= 0.5 else { return nil }
                last = time
                fusion.ingest(e, at: e.time)
                fusion.ingest(Evidence(kind: .contact, time: e.time, motion: 0.1, confidence: 0.9, detail: .empty), at: e.time)
                let r = fusion.evaluate(at: e.time)
                return (r.status, r.hintsMotion)
            }
        }
        let cat = statuses(Self.run(.cat, seconds: 600) { _, g in SIMD2(1 + g.gauss() * 0.1, -2.5 + g.gauss() * 0.1) }).dropFirst(20)
        #expect(cat.allSatisfy { $0.0 == .calm && !$0.1 })
        let walker = statuses(Self.run(seconds: 5) { t, g in SIMD2(-2.5 + Float(t) + g.gauss() * 0.05, -3 + g.gauss() * 0.05) }).suffix(4)
        #expect(walker.allSatisfy { $0.0 == .motion })
    }
}
