import Testing
import Foundation
import simd
import RadarKit
@testable import LinkCore

/// A phone in the room: 1.3 m high unless told otherwise, looking along -z, slightly down. 1920 x 1440 sensor, about 65° wide.
func camera(height: Float = 1.3, pitchDown: Float = 15, turn: ImageTurn = .right, yaw: Float = 0, at xz: SIMD2<Float> = .zero) -> CameraView {
    let roll: Float = switch turn { case .up: 0; case .right: -.pi / 2; case .left: .pi / 2; case .down: .pi }
    let q = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)) * simd_quatf(angle: -pitchDown * .pi / 180, axis: SIMD3(1, 0, 0)) * simd_quatf(angle: roll, axis: SIMD3(0, 0, 1))
    var m = simd_float4x4(q); m.columns.3 = SIMD4(xz.x, height, xz.y, 1)
    return CameraView(cameraToWorld: m, focal: SIMD2(1500, 1500), centre: SIMD2(960, 720), imageSize: SIMD2(1920, 1440), turn: ImageTurn.upright(cameraToWorld: m))
}

/// Independent of `ray`: world point through the inverse camera matrix to an upright image point.
func project(_ p: SIMD3<Float>, _ c: CameraView) -> SIMD2<Float> {
    let v = c.cameraToWorld.inverse * SIMD4(p, 1)
    let u = SIMD2(c.focal.x * v.x / -v.z + c.centre.x, c.focal.y * -v.y / -v.z + c.centre.y) / c.imageSize
    switch c.turn { case .up: return u; case .down: return 1 - u; case .right: return SIMD2(1 - u.y, u.x); case .left: return SIMD2(u.y, 1 - u.x) }
}

func view(_ subject: Subject, at p: SIMD3<Float>, height: Float, width: Float = 0.5, from c: CameraView, feetHiddenBelow: Float = 0) -> SubjectView {
    let foot = project(p + SIMD3(0, feetHiddenBelow, 0), c), top = project(p + SIMD3(0, height, 0), c)
    let half = abs(project(p + SIMD3(width / 2, height / 2, 0), c).x - project(p + SIMD3(0, height / 2, 0), c).x)
    let x = (foot.x + top.x) / 2
    return SubjectView(subject: subject, box: ImageBox(minX: x - half, minY: top.y, maxX: x + half, maxY: min(foot.y, 1)), foot: foot, top: top)
}

let ground = Floor(y: 0, isConfirmed: true)

@Suite struct GeometryTests {
    @Test(arguments: ImageTurn.allCases) func uprightIsFoundFromGravity(turn: ImageTurn) {
        let c = camera(turn: turn)
        #expect(c.turn == turn)
        // Whatever the turn, higher in the room is higher in the picture, and right is right.
        let low = project(SIMD3(0, 0, -3), c), high = project(SIMD3(0, 1.5, -3), c), right = project(SIMD3(0.5, 0, -3), c)
        #expect(high.y < low.y); #expect(right.x > low.x)
        #expect(simd_length(simd_cross(c.ray(low), SIMD3(0, 0, -3) - c.position)) < 1e-2)
    }

    @Test func lookingStraightDownKeepsTheLastTurn() {
        let m = simd_float4x4(simd_quatf(angle: -.pi / 2, axis: SIMD3(1, 0, 0)))
        #expect(ImageTurn.upright(cameraToWorld: m, previous: .left) == .left)
    }

    @Test(arguments: ImageTurn.allCases) func footPointGivesPlaceAndHeight(turn: ImageTurn) throws {
        for (p, h) in [(SIMD3<Float>(0.4, 0, -3), Float(1.75)), (SIMD3(-0.5, 0, -4), 1.2)] {
            let c = camera(pitchDown: 12, turn: turn)
            let placed = try SubjectPlacer.place(view(.person, at: p, height: h, from: c), camera: c, floor: ground).get()
            #expect(placed.method == .foot)
            #expect(simd_distance(placed.position, p) < 0.02)
            #expect(abs(placed.height! - h) < 0.03)
            #expect(abs(placed.width! - 0.5) < 0.05)
        }
    }

    @Test func pixelNoiseStaysWithinTheStatedSigma() throws {
        var g = Seeded(11), inside = 0
        let c = camera(), p = SIMD3<Float>(0.3, 0, -3.5)
        for _ in 0..<400 {
            var v = view(.person, at: p, height: 1.7, from: c)
            v.foot += SIMD2(g.gauss(), g.gauss()) * 0.006; v.top += SIMD2(g.gauss(), g.gauss()) * 0.006
            let placed = try SubjectPlacer.place(v, camera: c, floor: ground).get()
            if simd_distance(placed.position, p) < 2 * placed.sigma { inside += 1 }
        }
        #expect(inside > 380)
    }

    @Test func hiddenFeetAreNotPlacedByGuessing() {
        let c = camera(pitchDown: 5), p = SIMD3<Float>(0, 0, -3)
        // Behind a sofa: the lowest visible point is 0.9 m up. The naive foot ray lands far behind and gives a giant.
        let hidden = view(.person, at: p, height: 1.75, from: c, feetHiddenBelow: 0.9)
        #expect(SubjectPlacer.place(hidden, camera: c, floor: ground) == .failure(PlacementError(.feetHidden)))
        // Feet below the picture.
        let near = SIMD3<Float>(0, 0, -1.2), cut = view(.person, at: near, height: 1.75, from: c)
        #expect(cut.foot.y > 1)
        #expect(SubjectPlacer.place(cut, camera: c, floor: ground) == .failure(PlacementError(.feetHidden)))
    }

    @Test func hiddenFeetUseTheHeightMeasuredBefore() throws {
        let c = camera(height: 0.9, pitchDown: -5), p = SIMD3<Float>(0.2, 0, -3)
        let hidden = view(.person, at: p, height: 1.75, from: c, feetHiddenBelow: 0.6)
        let placed = try SubjectPlacer.place(hidden, camera: c, floor: ground, known: KnownSubject(height: 1.75, position: p + SIMD3(0.1, 0, 0))).get()
        #expect(placed.method == .head); #expect(placed.height == nil)
        #expect(simd_distance(placed.position, p) < 0.1)
        // Camera at head height: the ray runs along the plane, so no answer.
        let level = camera(height: 1.7, pitchDown: 0)
        let same = view(.person, at: p, height: 1.75, from: level, feetHiddenBelow: 1.2)
        #expect(SubjectPlacer.place(same, camera: level, floor: ground, known: KnownSubject(height: 1.75, position: p)) == .failure(PlacementError(.feetHidden)))
    }

    /// Camera at eye level: the height looks normal at any distance, so only the width can tell.
    @Test func hiddenFeetAtEyeLevelAreCaughtByWidth() {
        let c = camera(height: 1.65, pitchDown: 0), hidden = view(.person, at: SIMD3(0, 0, -3), height: 1.75, from: c, feetHiddenBelow: 1.1)
        #expect(SubjectPlacer.place(hidden, camera: c, floor: ground) == .failure(PlacementError(.feetHidden)))
    }

    @Test func standingUpIsNotMistakenForHiddenFeet() throws {
        let c = camera(height: 0.9, pitchDown: -5), p = SIMD3<Float>(0, 0, -3)
        let placed = try SubjectPlacer.place(view(.person, at: p, height: 1.75, from: c), camera: c, floor: ground, known: KnownSubject(height: 1.25, position: p)).get()
        #expect(placed.method == .foot); #expect(simd_distance(placed.position, p) < 0.02)
    }

    @Test func depthPlacesACatOnASofa() throws {
        let c = camera(), seat = SIMD3<Float>(0.3, 0.45, -2.5)
        var v = view(.cat, at: seat, height: 0.3, from: c)
        // Without depth the cat would be put on the floor behind the sofa.
        let naive = try SubjectPlacer.place(v, camera: c, floor: ground).get()
        #expect(simd_distance(naive.position, SIMD3(0.3, 0, -2.5)) > 0.8)
        let middle = seat + SIMD3(0, 0.15, 0)
        v.depth = (project(middle, c), -(c.cameraToWorld.inverse * SIMD4(middle, 1)).z)
        let placed = try SubjectPlacer.place(v, camera: c, floor: ground).get()
        #expect(placed.method == .depth)
        #expect(simd_distance(placed.position, SIMD3(0.3, 0, -2.5)) < 0.03)
        #expect(abs(placed.height! - 0.3) < 0.03)
        // It lies on the seat, not on the floor.
        #expect(abs(placed.span!.lowerBound - 0.45) < 0.03 && abs(placed.span!.upperBound - 0.75) < 0.03)
    }

    /// signal-5: a person behind a sofa. The head is where it is; nothing below the sofa's back was seen.
    @Test(arguments: [Float(0), 0.3, 0.8, 1.0]) func onlyTheVisibleSpanIsMeasured(hiddenBelow: Float) throws {
        let c = camera(height: 1.1, pitchDown: 5), p = SIMD3<Float>(0.4, 0, -2.5), middle = p + SIMD3(0, 1.3, 0)
        var v = view(.person, at: p, height: 1.75, from: c, feetHiddenBelow: hiddenBelow)
        v.depth = (project(middle, c), -(c.cameraToWorld.inverse * SIMD4(middle, 1)).z)
        let place = try SubjectPlacer.place(v, camera: c, floor: ground).get()
        #expect(place.method == .depth); #expect(abs(place.height! - 1.75) < 0.05)
        let span = try #require(place.span)
        #expect(abs(span.lowerBound - hiddenBelow) < 0.04 && abs(span.upperBound - 1.75) < 0.05)
        // To the end of the chain: the figure starts where the sofa ends.
        var tracker = SubjectTracker(), out: [PlacedSubject] = []
        for i in 0..<4 { out = tracker.update([Detection(subject: .person, confidence: 0.9, placement: place, outline: [[-0.5, 0], [0.5, 0], [0, 1]], box: v.box)], at: Double(i) * 0.1) }
        let figure = try #require(out.first?.figure)
        #expect(abs(figure.map(\.y).min()! - hiddenBelow) < 0.04 && abs(figure.map(\.y).max()! - 1.75) < 0.05)
        #expect(abs(figure.map(\.x).max()! - 0.25) < 0.04)
    }

    @Test func cutOffByThePictureIsNotSeenEither() throws {
        // Feet below the picture, with depth.
        let c = camera(pitchDown: 0), p = SIMD3<Float>(0, 0, -1.4), middle = p + SIMD3(0, 1.2, 0)
        var v = view(.person, at: p, height: 1.6, from: c)
        #expect(v.foot.y > 1)
        v.foot = SIMD2(0.5, 1)
        v.depth = (project(middle, c), -(c.cameraToWorld.inverse * SIMD4(middle, 1)).z)
        let span = try #require(try SubjectPlacer.place(v, camera: c, floor: ground).get().span)
        #expect(span.lowerBound > 0.2)
        #expect(project(p + SIMD3(0, span.lowerBound, 0), c).y > 0.99)
        // Head above the picture, no depth: the feet give the place, the picture's edge is the highest thing seen.
        let low = camera(height: 0.5, pitchDown: 15)
        var tall = view(.person, at: SIMD3(0, 0, -2.2), height: 1.75, from: low)
        #expect(tall.top.y < 0)
        tall.top = SIMD2(0.5, 0); tall.box.minY = 0
        let place = try SubjectPlacer.place(tall, camera: low, floor: ground).get()
        #expect(place.method == .foot && place.height == nil)
        #expect(place.span!.lowerBound < 0.02 && place.span!.upperBound < 1.7)
    }

    @Test func aHeadPlacedByItsHeightShowsOnlyWhatIsAboveTheTable() throws {
        let c = camera(height: 0.9, pitchDown: -5), p = SIMD3<Float>(0.2, 0, -3)
        let hidden = view(.person, at: p, height: 1.75, from: c, feetHiddenBelow: 0.6)
        let place = try SubjectPlacer.place(hidden, camera: c, floor: ground, known: KnownSubject(height: 1.75, position: p)).get()
        #expect(place.method == .head)
        #expect(abs(place.span!.lowerBound - 0.6) < 0.05 && abs(place.span!.upperBound - 1.75) < 0.05)
    }

    @Test func noFloorAndTooFar() {
        let c = camera(height: 0.4, pitchDown: 3)
        let far = view(.person, at: SIMD3(0, 0, -9), height: 1.7, from: c)
        #expect(SubjectPlacer.place(far, camera: c, floor: nil) == .failure(PlacementError(.noFloor)))
        #expect(SubjectPlacer.place(far, camera: c, floor: ground) == .failure(PlacementError(.tooFar)))
    }

    @Test func floorIsNotTheTable() {
        let table = FloorCandidate(y: 0.75, area: 2, isFloor: false), floor = FloorCandidate(y: 0.01, area: 1, isFloor: true), rug = FloorCandidate(y: 0.03, area: 0.4, isFloor: false)
        #expect(Floor.choose(from: [table, rug, floor], cameraY: 1.3) == Floor(y: 0.01, isConfirmed: true))
        #expect(Floor.choose(from: [table], cameraY: 1.3) == Floor(y: 0.75, isConfirmed: false))
        #expect(Floor.choose(from: [FloorCandidate(y: 2.4, area: 9, isFloor: true)], cameraY: 1.3) == nil)
        #expect(Floor.choose(from: [FloorCandidate(y: 0, area: 0.2, isFloor: false)], cameraY: 1.3) == nil)
    }

    @Test func bodyDepthIgnoresBackgroundAtTheEdge() {
        var g = Seeded(12)
        let body = (0..<40).map { _ in (point: SIMD2<Float>(0.5, 0.5), metres: 2.5 + g.gauss() * 0.04) }, wall = (0..<14).map { _ in (point: SIMD2<Float>(0.6, 0.4), metres: Float(4.6)) }
        let depth = BodyDepth.estimate(body + wall)
        #expect(abs(depth!.metres - 2.5) < 0.05); #expect(abs(depth!.point.x - 0.5) < 1e-4)
        #expect(BodyDepth.estimate(Array(body.prefix(5))) == nil)
        #expect(BodyDepth.estimate((0..<40).map { (point: SIMD2<Float>(0, 0), metres: 0.5 + Float($0) * 0.13) }) == nil)
    }
}

@Suite struct OutlineTests {
    static func mask(_ w: Int, _ h: Int, _ inside: (Float, Float) -> Bool) -> SubjectMask {
        SubjectMask(width: w, height: h, isInside: (0..<h).flatMap { y in (0..<w).map { x in inside((Float(x) + 0.5) / Float(w), (Float(y) + 0.5) / Float(h)) } })
    }
    static func contains(_ polygon: [SIMD2<Float>], _ p: SIMD2<Float>) -> Bool {
        var inside = false, j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[i], b = polygon[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }
    /// Two legs, body, head.
    static func figure(_ x: Float, _ y: Float) -> Bool {
        hypot(x - 0.5, y - 0.25) < 0.05 || (abs(x - 0.5) < 0.09 && y > 0.28 && y < 0.6) || (abs(abs(x - 0.5) - 0.06) < 0.025 && y >= 0.55 && y < 0.85)
    }

    @Test func outlineFollowsTheMask() throws {
        let shape = try #require(MaskOutline.measure(Self.mask(384, 512, Self.figure), detection: ImageBox(minX: 0.4, minY: 0.2, maxX: 0.6, maxY: 0.85)))
        #expect(shape.outline.count == 40)
        #expect(shape.outline.allSatisfy { abs($0.x) <= 0.5 && (0...1).contains($0.y) })
        #expect(abs(shape.outline.map(\.y).min()!) < 0.01); #expect(abs(shape.outline.map(\.y).max()! - 1) < 0.01)
        var wrong = 0, total = 0
        for i in 0..<60 { for j in 0..<60 {
            let p = SIMD2<Float>((Float(i) + 0.5) / 60 - 0.5, (Float(j) + 0.5) / 60)
            let image = (0.5 + p.x * shape.box.width, shape.box.maxY - p.y * shape.box.height)
            total += 1; if Self.contains(shape.outline, p) != Self.figure(image.0, image.1) { wrong += 1 }
        } }
        #expect(Double(wrong) / Double(total) < 0.05)
        #expect(abs(shape.foot.x - 0.5) < 0.01); #expect(abs(shape.foot.y - 0.85) < 0.01)
        #expect(!shape.interior.isEmpty); #expect(shape.interior.allSatisfy { Self.figure($0.x, $0.y) })
    }

    @Test func noiseSpecksDoNotJoinTheOutline() throws {
        var g = Seeded(21)
        var mask = Self.mask(384, 512, Self.figure)
        for _ in 0..<300 { mask.isInside[Int.random(in: 0..<mask.isInside.count, using: &g)] = true }
        let shape = try #require(MaskOutline.measure(mask, detection: ImageBox(minX: 0.4, minY: 0.2, maxX: 0.6, maxY: 0.85)))
        #expect(abs(shape.box.minX - 0.41) < 0.02); #expect(abs(shape.box.maxY - 0.85) < 0.01)
    }

    @Test func aMaskOfSomethingElseGivesNoOutline() {
        let sofa = Self.mask(256, 256) { x, y in x > 0.1 && x < 0.9 && y > 0.4 }
        #expect(MaskOutline.measure(sofa, detection: ImageBox(minX: 0.4, minY: 0.35, maxX: 0.55, maxY: 0.5)) == nil)
        #expect(MaskOutline.measure(Self.mask(256, 256) { _, _ in false }, detection: ImageBox(minX: 0, minY: 0, maxX: 1, maxY: 1)) == nil)
        let speck = Self.mask(256, 256) { x, y in x < 0.01 && y < 0.01 }
        #expect(MaskOutline.measure(speck, detection: ImageBox(minX: 0, minY: 0, maxX: 0.5, maxY: 0.5)) == nil)
    }

    @Test func shapeTouchingTheBorderAndConcaveShapeTrace() throws {
        let full = try #require(MaskOutline.measure(Self.mask(64, 64) { _, _ in true }, detection: ImageBox(minX: 0, minY: 0, maxX: 1, maxY: 1)))
        #expect(full.box == ImageBox(minX: 0, minY: 0, maxX: 1, maxY: 1))
        // An L joined at its topmost-leftmost corner: both arms must be in the outline.
        let l = try #require(MaskOutline.measure(Self.mask(100, 100) { x, y in x > 0.1 && y > 0.1 && x < 0.9 && y < 0.9 && (x < 0.15 || y < 0.15) }, detection: ImageBox(minX: 0.1, minY: 0.1, maxX: 0.9, maxY: 0.9)))
        #expect(l.outline.contains { $0.x > 0.45 && $0.y > 0.9 }); #expect(l.outline.contains { $0.x < -0.45 && $0.y < 0.1 })
    }
}

@Suite struct AlignmentTests {
    @Test func recoversAKnownRotationAndShift() throws {
        var g = Seeded(31)
        for _ in 0..<200 {
            let truth = WorldAlignment(yaw: .random(in: -3.1...3.1, using: &g), translation: SIMD3(g.gauss() * 4, g.gauss(), g.gauss() * 4), residual: 0)
            let source = [SIMD3<Float>(0.3, -1.2, -1), SIMD3(2.1, -1.2, -2.2)]
            let noisy = source.map { truth.apply($0) + SIMD3(g.gauss(), g.gauss(), g.gauss()) * 0.01 }
            let found = try WorldAlignment.solve(from: source, to: noisy).get()
            let cat = SIMD3<Float>(1.5, -1.2, -4)
            #expect(simd_distance(found.apply(cat), truth.apply(cat)) < 0.12)
        }
    }

    @Test func badPointsAreRefused() {
        let a = [SIMD3<Float>(0, 0, 0), SIMD3(2, 0, 0)]
        #expect(WorldAlignment.solve(from: [a[0]], to: [a[0]]) == .failure(.needsTwoPoints))
        #expect(WorldAlignment.solve(from: [.zero, SIMD3(0.3, 0, 0)], to: [.zero, SIMD3(0.3, 0, 0)]) == .failure(.tooClose))
        guard case .failure(.mismatch) = WorldAlignment.solve(from: a, to: [.zero, SIMD3(2.6, 0, 0)]) else { Issue.record(); return }
        // One phone took a table for the floor on one point.
        guard case .failure(.mismatch) = WorldAlignment.solve(from: a, to: [.zero, SIMD3(1.9, 0.7, 0)]) else { Issue.record(); return }
    }

    @Test func positionsAreSharedOnlyInAnAgreedFrame() throws {
        var gate = SpatialGate()
        let epoch = UUID(), map = UUID()
        let local = sampleFrame(space: .local(epoch: epoch)), mapped = sampleFrame(space: .shared(mapID: map))
        #expect(gate.shared(local) == nil); #expect(gate.shared(mapped) == nil)
        gate.acceptMap(map)
        #expect(gate.shared(mapped) == mapped); #expect(gate.shared(sampleFrame(space: .shared(mapID: UUID()))) == nil)
        gate.setManual(WorldAlignment(yaw: .pi / 2, translation: SIMD3(1, 0, 0), residual: 0), epoch: epoch)
        let moved = try #require(gate.shared(local))
        #expect(simd_distance(moved.subjects[0].tracked.position, SIMD3(-2.5 + 1, -1.1, -1.25)) < 1e-4)
        #expect(simd_distance(moved.cameraHeading, SIMD2(-1, 0)) < 1e-4)
        #expect(gate.shared(sampleFrame(space: .local(epoch: UUID()))) == nil) // room phone lost its origin
        gate.reset()
        #expect(gate.shared(local) == nil); #expect(gate.shared(mapped) == nil)
    }
}

@Suite struct PolicyTests {
    @Test func heatSlowsThenStops() {
        let steps = [NodeStatus.Heat.normal, .warm, .hot].map { NodePolicy.interval($0)! }
        #expect(steps == steps.sorted()); #expect(NodePolicy.interval(.critical) == nil); #expect(!NodePolicy.wantsAnimalOutline(.hot))
    }
    @Test func lightHasHysteresis() {
        #expect(NodePolicy.light(ambientIntensity: 1000, previous: .dark) == .ok); #expect(NodePolicy.light(ambientIntensity: 20, previous: .ok) == .dark)
        #expect(NodePolicy.light(ambientIntensity: 75, previous: .dark) == .dark); #expect(NodePolicy.light(ambientIntensity: 75, previous: .dim) == .dim)
    }
    @Test func rateIsMeasured() {
        var meter = RateMeter()
        for i in 0..<30 { meter.tick(Double(i) * 0.1) }
        #expect(abs(meter.rate(at: 2.95) - 10) < 0.5); #expect(meter.rate(at: 10) == 0)
    }
}
