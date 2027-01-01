import Testing
import Foundation
import simd
import RadarKit
@testable import LinkCore

@Suite struct TrackerTests {
    static func box(_ p: SIMD3<Float>) -> ImageBox { let x = 0.5 + p.x / 8; return ImageBox(minX: x - 0.06, minY: 0.3, maxX: x + 0.06, maxY: 0.8) }
    static func detection(_ p: SIMD3<Float>, _ s: Subject = .person, sigma: Float = 0.12, height: Float? = 1.7, outline: [SIMD2<Float>] = []) -> Detection {
        Detection(subject: s, confidence: 0.8, position: p, sigma: sigma, height: height, outline: outline, span: outline.isEmpty ? nil : 0...(height ?? 1), box: box(p))
    }

    @Test func smoothsNoiseAndKeepsOneIdentity() {
        var g = Seeded(41), tracker = SubjectTracker(), ids = Set<UUID>(), raw: Float = 0, smooth: Float = 0
        for i in 0..<200 {
            let t = Double(i) * 0.1, truth = SIMD3<Float>(-3 + Float(i) * 0.03, 0, -3)
            let measured = truth + SIMD3(g.gauss(), 0, g.gauss()) * 0.12
            let found = Double.random(in: 0..<1, using: &g) > 0.15 // misses 15 % of images
            let out = tracker.update(found ? [Self.detection(measured, height: 1.7 + g.gauss() * 0.08)] : [], at: t)
            out.forEach { ids.insert($0.id) }
            if i > 20, found, let o = out.first { raw += simd_distance_squared(measured, truth); smooth += simd_distance_squared(o.tracked.position, truth); #expect(abs(o.tracked.height - 1.7) < 0.1) }
        }
        #expect(ids.count == 1)
        #expect(smooth < raw * 0.7)
    }

    @Test func speedIsMeasured() throws {
        var tracker = SubjectTracker(), last: PlacedSubject?
        for i in 0..<40 { last = tracker.update([Self.detection(SIMD3(-2 + Float(i) * 0.1, 0, -3), sigma: 0.05)], at: Double(i) * 0.1).first }
        #expect(abs(try #require(last?.speed) - 1) < 0.1); #expect(last?.movement == .moving)
    }

    @Test func aFlashOfOneImageShowsNothing() {
        var g = Seeded(42), tracker = SubjectTracker()
        for i in 0..<600 {
            // False detections in 10 % of images, anywhere in the room.
            let flash = Double.random(in: 0..<1, using: &g) < 0.1 ? [Self.detection(SIMD3(.random(in: -3...3, using: &g), 0, .random(in: -6 ... -1, using: &g)))] : []
            #expect(tracker.update(flash, at: Double(i) * 0.1).isEmpty)
        }
    }

    @Test func noGhostAfterLoss() {
        var tracker = SubjectTracker()
        for i in 0..<20 { _ = tracker.update([Self.detection(SIMD3(Float(i) * 0.1, 0, -3))], at: Double(i) * 0.1) }
        let last = tracker.update([Self.detection(SIMD3(2, 0, -3))], at: 2.0)
        #expect(last.count == 1)
        for i in 1...20 {
            let t = 2 + Double(i) * 0.1, out = tracker.update([], at: t)
            // Never dated newer than it was seen, never moved on by itself, gone quickly.
            for o in out { #expect(o.tracked.time == 2.0); #expect(simd_distance(o.tracked.position, SIMD3(2, 0, -3)) < 0.05) }
            if t > 2.36 { #expect(out.isEmpty) }
        }
    }

    @Test func aGapInTheCameraStartsOver() {
        var tracker = SubjectTracker()
        for i in 0..<10 { _ = tracker.update([Self.detection(SIMD3(0, 0, -3))], at: Double(i) * 0.1) }
        #expect(tracker.update([Self.detection(SIMD3(0, 0, -3))], at: 9).isEmpty)
    }

    @Test func twoPeopleCrossingKeepTheirIdentity() {
        var g = Seeded(43), tracker = SubjectTracker(), left: UUID?, right: UUID?, last: [PlacedSubject] = []
        for i in 0..<60 {
            let s = Float(i) * 0.1
            let a = SIMD3<Float>(-3 + s, 0, -3), b = SIMD3<Float>(3 - s, 0, -3.9)
            func n() -> SIMD3<Float> { SIMD3(g.gauss(), 0, g.gauss()) * 0.06 }
            var found = [Self.detection(a + n(), sigma: 0.08), Self.detection(b + n(), sigma: 0.08)]
            if Bool.random(using: &g) { found.reverse() }
            last = tracker.update(found, at: Double(i) * 0.1)
            if i == 10 { left = last.min { $0.tracked.position.x < $1.tracked.position.x }?.id; right = last.max { $0.tracked.position.x < $1.tracked.position.x }?.id }
        }
        #expect(last.count == 2); #expect(left != right)
        #expect(last.max { $0.tracked.position.x < $1.tracked.position.x }?.id == left)
    }

    @Test func aPersonNeverTurnsIntoACatAndLabelsAreVoted() {
        var g = Seeded(44), tracker = SubjectTracker()
        for i in 0..<10 { _ = tracker.update([Self.detection(SIMD3(0, 0, -3), .person)], at: Double(i) * 0.1) }
        #expect(tracker.update([Self.detection(SIMD3(0, 0, -3), .cat, height: 0.3)], at: 1.0).allSatisfy { $0.tracked.subject == .person })
        var cats = SubjectTracker(), ids = Set<UUID>()
        for i in 0..<100 {
            let out = cats.update([Self.detection(SIMD3(1, 0, -2), Double.random(in: 0..<1, using: &g) < 0.2 ? .dog : .cat, height: 0.3)], at: Double(i) * 0.1)
            out.forEach { ids.insert($0.id) }
            if i > 15 { #expect(out.first?.tracked.subject == .cat) }
        }
        #expect(ids.count == 1)
    }

    @Test func oldOutlineIsNotKept() {
        var tracker = SubjectTracker(), out: [PlacedSubject] = []
        let shape: [SIMD2<Float>] = [SIMD2(-0.5, 0), SIMD2(0.5, 0), SIMD2(0, 1)]
        for i in 0..<5 { out = tracker.update([Self.detection(SIMD3(0, 0, -3), outline: shape)], at: Double(i) * 0.1) }
        #expect(out.first?.tracked.outline == shape)
        for i in 5..<10 { out = tracker.update([Self.detection(SIMD3(0, 0, -3))], at: Double(i) * 0.1) }
        #expect(out.first?.tracked.outline.isEmpty == true)
    }

    /// signal-5: the outline keeps the heights it was seen at, while the height of the whole person stays known.
    @Test func outlineKeepsTheHeightsOfItsOwnImage() {
        var tracker = SubjectTracker(), out: [PlacedSubject] = []
        let shape: [SIMD2<Float>] = [SIMD2(-0.5, 0), SIMD2(0.5, 0), SIMD2(0, 1)]
        for i in 0..<8 {
            var d = Self.detection(SIMD3(0, 0, -3), height: i < 5 ? 1.7 : nil, outline: shape)
            d.span = i < 5 ? 0...1.7 : 0.8...1.7; d.width = 0.5
            out = tracker.update([d], at: Double(i) * 0.1)
        }
        #expect(out.first?.tracked.height == 1.7)
        #expect(out.first?.tracked.outlineBottom == 0.8 && out.first?.tracked.outlineTop == 1.7)
        // An outline without measured heights is not drawn at guessed ones.
        for i in 8..<13 { var d = Self.detection(SIMD3(0, 0, -3), outline: shape); d.span = nil; out = tracker.update([d], at: Double(i) * 0.1) }
        #expect(out.first?.tracked.outline.isEmpty == true && out.first?.figure == nil)
    }

    @Test func doubleDetectionIsOneSubject() {
        var tracker = SubjectTracker(), out: [PlacedSubject] = []
        for i in 0..<10 { out = tracker.update([Self.detection(SIMD3(0, 0, -3)), Self.detection(SIMD3(0.05, 0, -3.1))], at: Double(i) * 0.1) }
        #expect(out.count == 1)
    }

    /// Whole chain: image boxes with noise of a person who walks behind a table and comes out again.
    @Test func walkingBehindATableDoesNotJumpAway() throws {
        var g = Seeded(45), tracker = SubjectTracker(), worst: Float = 0, seenBehind = 0, ids = Set<UUID>()
        let c = camera(height: 0.9, pitchDown: 0)
        for i in 0..<80 {
            let p = SIMD3<Float>(-1.2 + Float(i) * 0.03, 0, -3.5), behind = (30..<50).contains(i)
            var v = view(.person, at: p, height: 1.75, from: c, feetHiddenBelow: behind ? 0.7 : 0)
            v.foot += SIMD2(g.gauss(), g.gauss()) * 0.003; v.top += SIMD2(g.gauss(), g.gauss()) * 0.003
            var found: [Detection] = []
            if case .success(let place) = SubjectPlacer.place(v, camera: c, floor: ground, known: tracker.known(for: .person, box: v.box)) {
                found = [Detection(subject: .person, confidence: 0.9, position: place.position, sigma: place.sigma, height: place.height, box: v.box)]
            }
            for o in tracker.update(found, at: Double(i) * 0.1) { ids.insert(o.id); worst = max(worst, simd_distance(o.tracked.position, p)); if behind { seenBehind += 1 } }
        }
        #expect(ids.count == 1); #expect(worst < 0.6); #expect(seenBehind > 15)
    }
}
