import Testing
import Foundation
import simd
import RadarKit
@testable import XrayCore

private func reduced(_ m: ScanMesh, _ voxel: Float = 0.06) -> ScanMesh {
    var r = MeshReducer(voxel: voxel); r.add(m); return r.finish()
}
private let salon = MappedRoom(room: Room(id: SyntheticHome.salonID, name: "Salon"), marks: [SIMD3(2.8, 0.1, 2.8)])
private let bedroom = MappedRoom(room: Room(id: SyntheticHome.bedroomID, name: "Yatak odası"), marks: [SIMD3(6, 0.1, 2.7)])

/// Rotation about the vertical axis plus a shift: a scan never starts parallel to the walls.
private func turned(_ m: ScanMesh, _ angle: Float, _ shift: SIMD3<Float> = .zero) -> ScanMesh {
    var o = m
    o.positions = m.positions.map { SIMD3($0.x * cos(angle) + $0.z * sin(angle), $0.y, -$0.x * sin(angle) + $0.z * cos(angle)) + shift }
    return o
}

@Suite struct ReduceTests {
    @Test func shrinksAndKeepsTheRoomInPlace() {
        let raw = SyntheticHome.flat(noise: 0.01, step: 0.04).mesh
        let m = reduced(raw, 0.08)
        #expect(m.faces.count < raw.faces.count / 3)
        let b = m.bounds, r = raw.bounds
        #expect(simd_distance(b.min, r.min) < 0.1 && simd_distance(b.max, r.max) < 0.1)
        #expect(m.classes.count == m.faces.count)
    }

    @Test func seamBetweenTwoAnchorsCloses() {
        // The same wall delivered as two anchors whose shared border differs by a few millimetres.
        var a = SyntheticHome(step: 0.05, noise: 0.003, seed: 1), b = SyntheticHome(step: 0.05, noise: 0.003, seed: 2)
        a.quad(SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 2, 0), .wall)
        b.quad(SIMD3(1, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 2, 0), .wall)
        var r = MeshReducer(voxel: 0.06); r.add(a.mesh); r.add(b.mesh)
        let chains = MeshSlicer.chains(MeshSlicer.slice(r.finish(), axis: 1, at: 1.02))
        #expect(chains.count == 1)
    }

    @Test func dropsSpeckleButKeepsFurniture() {
        var h = SyntheticHome(noise: 0.005)
        h.block(x: 0...0.5, z: 0...0.5, top: 0.5, .table)
        let n = reduced(h.mesh).faces.count
        h.quad(SIMD3(3, 0, 3), SIMD3(0.12, 0, 0), SIMD3(0, 0.12, 0), .none)
        #expect(reduced(h.mesh).faces.count == n)
    }

    @Test func budgetIsRespected() {
        let m = SyntheticHome.flat(step: 0.05).mesh
        let r = MeshReducer.reduce([m], voxel: 0.05, maxFaces: 12_000)
        #expect(r.mesh.faces.count <= 12_000 && r.mesh.faces.count > 2_000)
        #expect(r.voxel > 0.05)
    }

    @Test func brokenVerticesAreIgnored() {
        var m = SyntheticHome.flat().mesh
        let n = reduced(m).faces.count
        let i = UInt32(m.positions.count)
        m.positions += [SIMD3(.nan, 0, 0), SIMD3(.infinity, 0, 0), SIMD3(1e30, 0, 0)]
        m.faces += [SIMD3(i, i + 1, i + 2), SIMD3(0, 1, i), SIMD3(0, 1, 4_000_000_000)]
        m.classes += [.wall, .wall, .wall]
        #expect(reduced(m).faces.count == n)
    }
}

@Suite struct CodecTests {
    let scan = SyntheticHome.sampleScan(at: 788_000_000)

    @Test func roundTrip() throws {
        let data = try ScanCodec.encode(scan)
        let back = try ScanCodec.decode(data)
        #expect(back == scan)
        // Compact: well under the 12 + 12 bytes a plain float mesh needs per face.
        #expect(data.count < scan.faceCount * 14)
    }

    @Test func positionsSurviveToTheMillimetreAndBlocksWeld() {
        let m = reduced(SyntheticHome.flat().mesh)
        let back = MeshPacker.unpack(MeshPacker.pack(m))
        #expect(back.faces.count == m.faces.count)
        #expect(back.positions.count == m.positions.count)
        let mm = { (p: SIMD3<Float>) in SIMD3<Int32>((p * 1000).rounded(.toNearestOrEven)) }
        let have = Set(back.positions.map(mm))
        let lost = m.positions.filter { p in
            // One millimetre of slack for values that sit on a rounding edge.
            !have.contains(mm(p)) && !(-1...1).contains { d in (0..<3).contains { k in var q = mm(p); q[k] += Int32(d); return have.contains(q) } }
        }
        #expect(lost.count * 1000 < m.positions.count)
    }

    @Test func damageIsReportedNotDrawn() throws {
        let data = try ScanCodec.encode(scan)
        #expect(throws: ScanCodec.Failure.notAScan) { try ScanCodec.decode(Data("merhaba dünya".utf8)) }
        #expect(throws: ScanCodec.Failure.damaged) { try ScanCodec.decode(data.prefix(data.count / 2)) }
        var newer = data; newer[3] = 9
        #expect(throws: ScanCodec.Failure.newerVersion(9)) { try ScanCodec.decode(newer) }
        var bad = scan
        bad.chunks[0].indices = MeshPacker.data([UInt16](repeating: 65_535, count: bad.chunks[0].faceCount * 3))
        let d = try ScanCodec.encode(bad)
        #expect(throws: ScanCodec.Failure.damaged) { try ScanCodec.decode(d) }
    }

    @Test func storeReplacesBothFilesTogether() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "xray-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ScanStore(root: root)
        #expect(try store.loadScan() == nil)
        try store.save(scan, worldMap: Data([1, 2, 3]))
        var second = scan; second.id = UUID(); second.rooms[0].room.name = "Oturma odası"
        try store.save(second, worldMap: Data([4]))
        #expect(try store.loadScan() == second)
        #expect(store.loadWorldMap() == Data([4]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["current"])
        try store.delete()
        #expect(try store.loadScan() == nil && store.loadWorldMap() == nil)
    }
}

/// recovery-5 and recovery-9. The files are protected, so on a Mac these fail while its screen is locked.
@Suite struct UnfinishedWalkTests {
    let root = FileManager.default.temporaryDirectory.appending(path: "xray-\(UUID().uuidString)")
    let scan = SyntheticHome.sampleScan(at: 100)
    var store: ScanStore { ScanStore(root: root) }
    func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted() }
    /// A save that was cut off half way.
    func leaveHalfASave() throws {
        let half = root.appending(path: "next-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: half, withIntermediateDirectories: true)
        try Data(count: 1000).write(to: half.appending(path: "world.map"))
    }

    @Test func cutOffSavesAreRemovedAtLaunchBySavingAndByDeleting() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try leaveHalfASave(); try leaveHalfASave()
        store.clean()
        #expect(names() == [])
        try leaveHalfASave()
        try store.save(scan, worldMap: Data([1]))
        #expect(names() == ["current"])
        try leaveHalfASave()
        store.beginWalk()
        try store.saveDraft(scan, worldMap: Data([2]))
        try leaveHalfASave()
        try store.delete()
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func aDraftSurvivesAndLeavesTheOldScanAlone() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(scan, worldMap: Data([1]))
        store.beginWalk()
        var walk = scan; walk.id = UUID(); walk.scannedAt = 200; walk.rooms.removeLast()
        try store.saveDraft(walk, worldMap: Data([2]))
        walk.scannedAt = 300
        try store.saveDraft(walk, worldMap: Data([3]))
        #expect(store.unfinishedWalk() == .draft(savedAt: 300, rooms: ["Salon", "Yatak odası"]))
        let d = try #require(try store.loadDraft())
        #expect(d.scan == walk && d.worldMap == Data([3]))
        #expect(try store.loadScan() == scan && store.loadWorldMap() == Data([1]))
        // Finished: only the new scan is left.
        try store.save(walk, worldMap: Data([4]))
        #expect(store.unfinishedWalk() == nil && names() == ["current"])
    }

    @Test func aWalkWithoutADraftIsReportedOnce() {
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(store.unfinishedWalk() == nil)
        store.beginWalk()
        #expect(store.unfinishedWalk() == .lost)
        #expect(store.unfinishedWalk() == nil)
        store.beginWalk(); store.endWalk()
        #expect(store.unfinishedWalk() == nil)
    }

    @Test func aNewWalkReplacesTheDraft() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        store.beginWalk()
        try store.saveDraft(scan, worldMap: Data([2]))
        store.beginWalk()
        #expect(store.unfinishedWalk() == .lost)
    }

    /// The app was closed after the scan was in place and before its draft was gone.
    @Test func theDraftOfAFinishedScanIsNotOffered() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try store.save(scan, worldMap: Data([1]))
        store.beginWalk()
        try store.saveDraft(scan, worldMap: Data([1]))
        #expect(store.unfinishedWalk() == nil && names() == ["current"])
    }

    @Test func aDamagedDraftIsLostNotOffered() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        store.beginWalk()
        try store.saveDraft(scan, worldMap: Data([1]))
        try Data("bozuk".utf8).write(to: root.appending(path: "draft/scan.dxr"))
        #expect(store.unfinishedWalk() == .lost && names() == [])
    }
}

@Suite struct PlanTests {
    static let plan = PlanExtractor.plan(SyntheticHome.sampleScan(at: 0).mesh(), rooms: SyntheticHome.sampleScan(at: 0).rooms)

    /// Longest straight wall whose supporting line passes within `tol` of both points and which covers most of the way.
    func wall(_ p: HousePlan, _ a: SIMD2<Float>, _ b: SIMD2<Float>, facing n: SIMD2<Float>, tol: Float = 0.05) -> Bool {
        let steps = 40
        let covered = (0...steps).filter { i in
            let q = a + (b - a) * (Float(i) / Float(steps))
            return p.lines.contains { $0.kind == .wall && simd_dot($0.normal, n) > 0.95 && Polyline.distance(q, $0.a, $0.b) < tol }
        }.count
        return Float(covered) / Float(steps + 1) > 0.9
    }

    @Test func floorAndCeiling() {
        #expect(abs(Self.plan.floorY + 1.3) < 0.03)
        #expect(abs((Self.plan.ceilingY ?? 0) - 1.3) < 0.03)
    }

    @Test func bothFacesOfTheSharedWallAreFoundWithTheirSides() {
        #expect(wall(Self.plan, [4.5, 0.1], [4.5, 3.9], facing: [-1, 0]))
        #expect(wall(Self.plan, [4.62, 0.1], [4.62, 3.9], facing: [1, 0]))
        #expect(!wall(Self.plan, [2, 0.5], [2, 3.5], facing: [1, 0]))
    }

    @Test func doorwayStaysOpen() {
        let mid = SIMD2<Float>(3.65, 4)
        let nearest = Self.plan.lines.filter { $0.kind != .object }.map { Polyline.distance(mid, $0.a, $0.b) }.min()!
        #expect(nearest > 0.3)
    }

    @Test func lowFurnitureIsAnObjectNotAWall() {
        #expect(Self.plan.lines.contains { $0.kind == .object && Polyline.distance([2.05, 1.5], $0.a, $0.b) < 0.08 })
        #expect(!Self.plan.lines.contains { $0.kind == .wall && Polyline.distance([2.05, 1.5], $0.a, $0.b) < 0.2 })
    }

    @Test func wardrobeIsAnObjectWhenWallsAreClassified() {
        let front = Self.plan.lines.filter { Polyline.distance([7.5, 2.95], $0.a, $0.b) < 0.08 }
        #expect(!front.isEmpty && front.allSatisfy { $0.kind == .object && $0.support >= 3 })
        // Without any classification the walls must still be found.
        var m = SyntheticHome.flat().mesh
        m.classes = m.classes.map { _ in .none }
        let p = PlanExtractor.plan(reduced(m), rooms: [])
        #expect(wall(p, [4.5, 0.1], [4.5, 3.9], facing: [-1, 0]))
        #expect(abs(p.floorY + 1.3) < 0.04)
    }

    @Test func roomsMeetInTheDoorway() throws {
        let p = Self.plan
        #expect(p.room(at: [1, 3.5])?.name == "Salon")
        #expect(p.room(at: [7, 3])?.name == "Yatak odası")
        #expect(p.room(at: [0.5, 4.9])?.name == "Koridor")
        #expect(p.room(at: [-1, 1]) == nil)
        let s = try #require(p.region(SyntheticHome.salonID))
        #expect(abs(s.area - 18) < 0.8)
        #expect(abs(abs(Polyline.area(s.outline)) - 18) < 0.8)
        #expect(s.outline.count < 30)
        let shared = p.shared(scannedAt: 5, simulated: true)
        #expect(shared.rooms.count == 3 && shared.simulated)
        #expect(shared.room(at: [1, 3.5])?.name == "Salon")
        #expect(shared.room(at: [7, 3])?.name == "Yatak odası")
    }

    @Test func unmarkedCorridorIsNotGivenToANeighbour() {
        let p = PlanExtractor.plan(reduced(SyntheticHome.flat().mesh), rooms: [salon, bedroom])
        #expect(p.room(at: [1, 3.5])?.name == "Salon")
        #expect(p.room(at: [0.8, 4.8]) == nil)
        #expect(p.room(at: [7.5, 4.8]) == nil)
    }

    @Test func markNextToTheWallStillFillsTheRoom() {
        var r = salon; r.marks = [SIMD3(0.25, 0, 3.8)]
        let p = PlanExtractor.plan(reduced(SyntheticHome.flat().mesh), rooms: [r])
        #expect(p.room(at: [3.5, 1])?.name == "Salon")
    }

    @Test func markOutsideTheScanGivesAnEmptyRegion() {
        var r = salon; r.marks = [SIMD3(40, 0, 40)]
        let p = PlanExtractor.plan(reduced(SyntheticHome.flat().mesh), rooms: [r, bedroom])
        #expect(p.region(SyntheticHome.salonID)?.outline.isEmpty == true)
        #expect(p.shared(scannedAt: 0, simulated: false).rooms.map(\.room.name) == ["Yatak odası"])
    }

    @Test(arguments: [Float(0.21), 0.6, -1.1]) func turnedAndNoisyScanWorksToo(angle: Float) {
        // LiDAR-like: 4 cm triangles, 1.5 cm noise, 40 % of the walls unclassified.
        var m = SyntheticHome.flat(noise: 0.015, step: 0.045, seed: 99).mesh
        for f in m.classes.indices where m.classes[f] == .wall && (f / 7) % 5 < 2 { m.classes[f] = .none }
        let shift = SIMD3<Float>(-3, 0.4, 2)
        func q(_ x: Float, _ z: Float) -> SIMD2<Float> {
            [x * cos(angle) + z * sin(angle) + shift.x, -x * sin(angle) + z * cos(angle) + shift.z]
        }
        let marks = [salon, bedroom].map { r in MappedRoom(room: r.room, marks: r.marks.map { let p = q($0.x, $0.z); return SIMD3(p.x, 0.5, p.y) }) }
        let p = PlanExtractor.plan(reduced(turned(m, angle, shift)), rooms: marks)
        #expect(abs(p.floorY + 0.9) < 0.04)
        #expect(wall(p, q(4.5, 0.15), q(4.5, 3.85), facing: q(-1, 0) - q(0, 0), tol: 0.06))
        #expect(wall(p, q(4.62, 0.15), q(4.62, 3.85), facing: q(1, 0) - q(0, 0), tol: 0.06))
        #expect(p.room(at: q(1.2, 3.5))?.name == "Salon")
        #expect(p.room(at: q(6.5, 3))?.name == "Yatak odası")
        #expect(p.room(at: q(1, 4.8)) == nil)
        // The plan is turned so that walls run along the screen.
        let a = angle + p.alignment.truncatingRemainder(dividingBy: .pi / 2)
        let off = abs((-angle + p.alignment).remainder(dividingBy: .pi / 2)), off2 = abs(a.remainder(dividingBy: .pi / 2))
        #expect(min(off, off2) < 0.03)
    }

    @Test func emptyAndUselessMeshesGiveAnEmptyPlan() {
        #expect(PlanExtractor.plan(ScanMesh(), rooms: [salon]).isEmpty)
        var h = SyntheticHome(); h.quad(SIMD3(0, 0, 0), SIMD3(0, 0, 0.3), SIMD3(0.3, 0, 0), .floor)
        #expect(PlanExtractor.plan(h.mesh, rooms: []).lines.isEmpty)
    }
}

@Suite struct WallTests {
    let plan = PlanTests.plan

    @Test func findsTheSharedWallAndTheRoomBehind() throws {
        let hit = try #require(WallFinder.find(plan, from: [2, 2.8], towards: [1, 0]))
        #expect(abs(hit.point.x - 4.5) < 0.05)
        #expect(abs(hit.distance - 2.5) < 0.05)
        #expect(hit.normal.x < -0.99)
        let b = WallFinder.behind(plan, hit, towards: [1, 0])
        #expect(b.roomID == SyntheticHome.bedroomID && b.covered > 0.8)
    }

    @Test func outsideWallHasNothingBehind() throws {
        let hit = try #require(WallFinder.find(plan, from: [2, 2.5], towards: [0, -1]))
        let b = WallFinder.behind(plan, hit, towards: [0, -1])
        #expect(b.covered < 0.1 && b.roomID == nil)
    }

    @Test func noWallWhenLookingAtTheFloorOrAlongAWallOrThroughADoor() {
        #expect(WallFinder.find(plan, from: [2, 2.5], towards: [0.1, 0.1]) == nil)
        #expect(WallFinder.find(plan, from: [0.5, 3.9], towards: [1, 0.06]) == nil)
        // Through the open door the next wall is the far side of the hall, not the doorway.
        let hit = WallFinder.find(plan, from: [3.65, 2], towards: [0, 1])
        #expect(hit.map { abs($0.point.y - 5.4) < 0.06 } == true)
    }

    @Test func wardrobeInFrontOfAWallIsLookedThrough() {
        var p = plan
        p.lines = [PlanLine(a: [0, 0], b: [2, 0], normal: [0, 1], kind: .wall, support: 5),
                   PlanLine(a: [0.5, 0.6], b: [1.5, 0.6], normal: [0, 1], kind: .object, support: 5)]
        #expect(WallFinder.find(p, from: [1, 3], towards: [0, -1])?.line == 0)
        p.lines.removeFirst()
        #expect(WallFinder.find(p, from: [1, 3], towards: [0, -1])?.line == 0)
    }

    @Test func windowStaysInsideTheWallAndClipsTheNearRoom() throws {
        let hit = try #require(WallFinder.find(plan, from: [2, 2.8], towards: [1, 0]))
        let eye = SIMD3<Float>(2, 0.2, 2.8)
        let w = WallWindow.fitted(hit: hit, aim: simd_normalize(SIMD3(1, -0.5, 0)), eye: eye, tanHalfFov: [0.33, 0.7],
                                  floorY: plan.floorY, ceilingY: plan.ceilingY)
        #expect(w.centre.y - w.half.y >= plan.floorY && w.centre.y + w.half.y <= 1.31)
        func side(_ p: SIMD3<Float>) -> Float { simd_dot(w.behindPlane, SIMD4(p, 1)) }
        #expect(side(eye) < -2)
        #expect(side(SIMD3(6, 0, 2)) > 1.3)
        #expect(simd_dot(w.right, w.normal) == 0)
    }

    @Test func windowIgnoresAFlickerButFollowsARealTurn() {
        func win(_ x: Float, _ n: SIMD3<Float>) -> WallWindow { WallWindow(centre: SIMD3(x, 0, 0), normal: n, half: [0.5, 0.5]) }
        var t = WindowTracker()
        for i in 0..<30 { t.update(win(1, [1, 0, 0]), at: Double(i) / 60) }
        #expect(t.openness == 1)
        for i in 30..<34 { t.update(win(5, [0, 0, 1]), at: Double(i) / 60) }
        t.update(win(1, [1, 0, 0]), at: 34.0 / 60)
        #expect(t.window?.normal.x ?? 0 > 0.99)
        for i in 35..<40 { t.update(nil, at: Double(i) / 60) }
        #expect(t.openness == 1)
        for i in 40..<80 { t.update(win(5, [0, 0, 1]), at: Double(i) / 60) }
        #expect(t.window?.normal.z == 1)
        for i in 80..<140 { t.update(nil, at: Double(i) / 60) }
        #expect(t.window == nil && t.openness == 0)
    }

    @Test func mismatchNeedsPersistentlyFartherReadings() {
        var c = AlignmentCheck()
        for _ in 0..<200 { c.add(live: 1.2, expected: 2.5) }   // person or sofa in front
        #expect(!c.mismatch)
        for i in 0..<200 { c.add(live: i % 3 == 0 ? 3.5 : 2.55, expected: 2.5) }   // speckle
        #expect(!c.mismatch)
        for _ in 0..<25 { c.add(live: 3.4, expected: 2.5) }
        #expect(c.mismatch)
        for _ in 0..<40 { c.add(live: 2.5, expected: 2.5) }
        #expect(!c.mismatch)
    }
}

@Suite struct ContourTests {
    @Test func linesLieOnScannedSurfaceOnly() {
        let m = reduced(SyntheticHome.flat(noise: 0.004).mesh)
        let lines = ContourBuilder.lines(m, floorY: SyntheticHome.floorY)
        #expect(lines.count > 2000 && lines.count < m.faces.count * 2)
        for l in lines {
            let p = (l.a + l.b) / 2
            #expect(p.x > -0.05 && p.x < 8.15 && p.z > -0.05 && p.z < 5.45 && p.y < 1.32)
            // Nothing may float in the open middle of the salon at chest height.
            #expect(!(p.x > 1.2 && p.x < 4.3 && p.z > 0.3 && p.z < 3.8 && p.y > -0.7))
        }
    }

    @Test func doorHoleHasNoLines() {
        let m = reduced(SyntheticHome.flat(noise: 0.004).mesh)
        let lines = ContourBuilder.lines(m, floorY: SyntheticHome.floorY)
        #expect(!lines.contains { let p = ($0.a + $0.b) / 2; return p.x > 3.35 && p.x < 3.95 && p.z > 3.95 && p.z < 4.17 && p.y > -1.1 && p.y < 0.6 })
    }

    @Test func normalsFaceTheRoom() {
        var h = SyntheticHome(noise: 0.003); h.room(x: 0...3, z: 0...3)
        for l in ContourBuilder.lines(reduced(h.mesh), floorY: SyntheticHome.floorY) where abs(l.normal.y) < 0.2 {
            let p = (l.a + l.b) / 2
            #expect(simd_dot(SIMD3(1.5, p.y, 1.5) - p, l.normal) > 0)
        }
    }
}

@Suite struct LiveTests {
    let room = UUID()
    func person(_ t: TimeInterval, outline: [SIMD2<Float>] = []) -> TrackedSubject {
        TrackedSubject(subject: .person, position: [1, -1.3, 2], height: 1.7, outline: outline, time: t, confidence: 0.8)
    }

    @Test func subjectsFadeOutAndAreGoneAfterOnePointFiveSeconds() {
        var l = LiveLayer(); l.setSubjects([person(100)], now: 100)
        #expect(l.seen(at: 100.4).first?.opacity == 1)
        let mid = l.seen(at: 101).first?.opacity ?? 0
        #expect(mid > 0.3 && mid < 0.7)
        #expect(l.seen(at: 101.5).isEmpty)
    }

    @Test func aFastClockOnTheOtherPhoneDoesNotFreezeTheFigure() {
        var l = LiveLayer(); l.setSubjects([person(500)], now: 100)
        #expect(l.seen(at: 100.1).count == 1)
        #expect(l.seen(at: 101.6).isEmpty)
    }

    @Test func emptyListMeansNobodySeenNow() {
        var l = LiveLayer(); l.setSubjects([person(100)], now: 100); l.setSubjects([], now: 100.1)
        #expect(l.seen(at: 100.1).isEmpty)
    }

    @Test func tintNeedsTheSensorThresholdAndFades() {
        var l = LiveLayer()
        l.setMotion(room: room, level: 0.49, source: .radio, time: 10, now: 10)
        #expect(l.tints(at: 10).isEmpty)
        l.setMotion(room: room, level: 0.9, source: .radio, time: 11, now: 11)
        l.setMotion(room: room, level: 0.6, source: .contact, time: 11, now: 11)
        let t = l.tints(at: 12)
        #expect(t.count == 1 && t[0].sources == [.contact, .radio] && t[0].strength > 0.8)
        #expect((l.tints(at: 15).first?.strength ?? 0) < t[0].strength * 0.7)
        #expect(l.tints(at: 17.1).isEmpty)
        // Out-of-order and invalid values change nothing.
        l.setMotion(room: room, level: 1, source: .radio, time: 5, now: 18)
        l.setMotion(room: room, level: .nan, source: .sonar, time: 18, now: 18)
        l.setMotion(room: room, level: 1, source: .xray, time: 18, now: 18)
        #expect(l.tints(at: 18).isEmpty)
    }

    @Test func silhouetteStandsOnTheFloorAtMeasuredHeightAndFacesTheViewer() throws {
        let s = person(0, outline: [[-0.4, 0], [0.4, 0], [0.5, 0.7], [0, 1], [-0.5, 0.7]])
        let sil = try #require(Silhouette.make(s, width: 0.6, eye: [1, 0, -4]))
        #expect(abs((sil.points.map(\.y).max() ?? 0) - 0.4) < 1e-4 && abs((sil.points.map(\.y).min() ?? 0) + 1.3) < 1e-4)
        #expect(sil.points.allSatisfy { abs($0.z - 2) < 1e-4 })
        #expect(sil.triangles.count == 3)
        #expect(abs((sil.points.map(\.x).max() ?? 0) - 1.3) < 1e-4 && abs((sil.points.map(\.x).min() ?? 0) - 0.7) < 1e-4)
        // The shape leans to the camera's right; from the other side it must lean the other way.
        let lean = person(0, outline: [[-0.5, 0], [0.5, 0], [0.5, 1]])
        let same = try #require(Silhouette.make(lean, width: 0.6, eye: [1, 0, -4], seenFrom: [1.5, 0, -1]))
        let other = try #require(Silhouette.make(lean, width: 0.6, eye: [1, 0, -4], seenFrom: [1, 0, 6]))
        let top = { (s: Silhouette) in s.points.max { $0.y < $1.y }!.x - 1 }
        #expect(abs(top(same) + top(other)) < 1e-4 && abs(top(same)) > 0.29)
        // Height or width not measured: no body.
        #expect(Silhouette.make(s, width: nil, eye: .zero) == nil)
        var flat = s; flat.height = 0
        #expect(Silhouette.make(flat, width: 0.6, eye: .zero) == nil)
    }

    /// signal-5: a person behind a sofa, seen from 0.8 m up. Nothing may be drawn below that.
    @Test func silhouetteCoversOnlyTheVisibleSpan() throws {
        var s = person(0, outline: [[-0.4, 0], [0.4, 0], [0.5, 0.7], [0, 1], [-0.5, 0.7]])
        s.outlineBottom = 0.8; s.outlineTop = 1.7
        let sil = try #require(Silhouette.make(s, width: 0.6, eye: [1, 0, -4]))
        #expect(abs((sil.points.map(\.y).min() ?? 0) - (-1.3 + 0.8)) < 1e-4 && abs((sil.points.map(\.y).max() ?? 0) - (-1.3 + 1.7)) < 1e-4)
        // A span that makes no sense is not repaired.
        for (low, high) in [(Float(1.7), Float(0.8)), (.nan, 1.7), (0, .infinity), (-2, 1.7)] {
            s.outlineBottom = low; s.outlineTop = high
            #expect(Silhouette.make(s, width: 0.6, eye: [1, 0, -4]) == nil)
        }
    }

    @Test func noOutlineNoBody() {
        #expect(Silhouette.make(person(0), width: 0.5, eye: .zero) == nil)
        // A crossed outline is not repaired into something that was never measured.
        #expect(Silhouette.make(person(0, outline: [[-0.2, 0], [0.2, 1], [0.2, 0], [-0.2, 1]]), width: 0.5, eye: .zero) == nil)
        #expect(Silhouette.make(person(0, outline: [[-0.2, 0], [.nan, 1], [0.2, 0]]), width: 0.5, eye: .zero) == nil)
    }

    @Test func triangulationCoversConcaveShapeExactly() throws {
        let u: [SIMD2<Float>] = [[0, 0], [3, 0], [3, 3], [2, 3], [2, 1], [1, 1], [1, 3], [0, 3]]
        for ring in [u, u.reversed()] {
            let t = try #require(Polyline.triangulate(ring))
            let a = t.reduce(Float(0)) { $0 + abs(Polyline.area([ring[Int($1.x)], ring[Int($1.y)], ring[Int($1.z)]])) }
            #expect(abs(a - 7) < 1e-4)
        }
    }
}

@Suite struct AdviceTests {
    @Test func darkRoomIsNamedAsTheReason() {
        #expect(Advisor.relocalising(3, tracking: .relocalising, lightNow: 200, lightScan: 1000).hint.text.contains("Lambaları aç"))
        #expect(!Advisor.relocalising(3, tracking: .relocalising, lightNow: 800, lightScan: 1000).hint.text.contains("Lambaları aç"))
        let f = Advisor.relocalising(50, tracking: .relocalising, lightNow: nil, lightScan: nil)
        #expect(f.failed && !f.hint.isEmpty)
        #expect(!Advisor.relocalising(44, tracking: .relocalising, lightNow: 1000, lightScan: 1000).failed)
    }
    @Test func stamp() {
        let t = ISO8601DateFormatter().date(from: "2026-12-27T19:15:00Z")!.timeIntervalSinceReferenceDate
        #expect(Advisor.stamp(t, simulated: false, timeZone: TimeZone(identifier: "Europe/Istanbul")!) == "Tarama: 27 Aralık 22:15, canlı değil")
        #expect(Advisor.stamp(t, simulated: true).contains("Örnek"))
    }
    @Test func scanningIsQuietWhenAllIsWell() { #expect(Advisor.scanning(tracking: .normal, light: 900) == nil) }

    /// device-12
    @Test func aHotPhoneAsksToFinish() throws {
        let a = try #require(Advisor.scanning(tracking: .normal, light: 900, isHot: true))
        #expect(a.title.text == "Telefon ısındı" && a.hint.text.contains("şimdi bitir") && a.hint.english.contains("Finish the scan now"))
        // Losing its place needs an answer sooner.
        #expect(Advisor.scanning(tracking: .tooFast, light: 900, isHot: true)?.title.text == "Çok hızlı")
    }

    @Test func everythingIsSaidInEnglishToo() {
        let t = ISO8601DateFormatter().date(from: "2026-12-27T19:15:00Z")!.timeIntervalSinceReferenceDate
        let zone = TimeZone(identifier: "Europe/Istanbul")!
        #expect(AppLanguage.using(.english) { Advisor.stamp(t, simulated: false, timeZone: zone) } == "Scan: 27 December 22:15, not live")
        #expect(AppLanguage.using(.english) { Advisor.stamp(t, simulated: true) } == "Sample home, not a real scan")
        #expect(AppLanguage.using(.english) { SyntheticHome.sampleScan(at: 0).rooms.map(\.room.name) } == ["Living room", "Bedroom", "Hallway"])
        let states: [TrackingNow] = [.starting, .normal, .relocalising, .tooFast, .tooFewFeatures, .lost]
        var all: [Advice] = [Advisor.drifting(tooFast: true, light: nil), Advisor.drifting(tooFast: false, light: 100), Advisor.drifting(tooFast: false, light: 900)]
        for s in states {
            for light: Float in [100, 1000, 5000] {
                all += [Advisor.scanning(tracking: s, light: light)].compactMap { $0 }
                all += [3, 20, 60].map { Advisor.relocalising($0, tracking: s, lightNow: light, lightScan: 1000) }
            }
        }
        for p in all.flatMap({ [$0.title, $0.hint] }) {
            #expect(!p.turkish.isEmpty && !p.english.isEmpty && p.turkish != p.english)
            let isPlain = p.english.allSatisfy(\.isASCII)
            #expect(isPlain)
        }
    }
}

@Suite struct FrustumTests {
    @Test func cullsWhatIsBehindTheCamera() {
        // Camera at the origin looking along -z, 90 degrees, Metal depth range.
        let n: Float = 0.05, f: Float = 30
        let m = simd_float4x4(columns: ([1, 0, 0, 0], [0, 1, 0, 0], [0, 0, f / (n - f), -1], [0, 0, n * f / (n - f), 0]))
        let fr = Frustum(viewProjection: m)
        #expect(fr.intersects(Box(min: [-1, -1, -5], max: [1, 1, -4])))
        #expect(!fr.intersects(Box(min: [-1, -1, 4], max: [1, 1, 5])))
        #expect(!fr.intersects(Box(min: [20, -1, -5], max: [22, 1, -4])))
        #expect(fr.intersects(Box(min: [-50, -50, -50], max: [50, 50, 50])))
    }
}

@Test func apartmentSizedMeshIsProcessedInReasonableTime() {
    // About 120 m2 of floor at ARKit density; the limit is generous because tests run unoptimised.
    var h = SyntheticHome(step: 0.05, noise: 0.01)
    for i in 0..<6 { let x = Float(i % 3) * 5, z = Float(i / 3) * 5; h.room(x: x...(x + 4.6), z: z...(z + 4.6)) }
    let clock = ContinuousClock()
    let t = clock.measure {
        let r = MeshReducer.reduce([h.mesh], voxel: 0.06, maxFaces: 300_000)
        let scan = RoomScan(scannedAt: 0, mesh: r.mesh, voxel: r.voxel, rooms: [])
        let p = PlanExtractor.plan(scan.mesh(), rooms: [])
        #expect(p.lines.filter { $0.kind == .wall }.count >= 24)
    }
    print("apartment:", h.mesh.faces.count, "faces,", t)
    #expect(t < .seconds(90))
}
