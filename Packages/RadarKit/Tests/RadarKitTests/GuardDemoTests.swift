import Testing
import Foundation
import simd
@testable import RadarKit

@Suite struct GuardTests {
    /// Runs one second per step and returns the actions with their time.
    private func run(_ g: inout GuardMachine, _ range: Range<Int>, _ r: (Int) -> (HomeStatus, Bool)) -> [(Int, GuardMachine.Action)] {
        range.flatMap { t in
            let (s, hint) = r(t)
            let reading = FusedReading(status: s, roomIDs: [], agreeing: [], sensors: [], age: 0, since: 0,
                                       hintsMotion: hint, simulated: false, explanation: "")
            return g.update(reading, uptime: Double(t)).map { (t, $0) }
        }
    }

    @Test func leavingTheHouseDoesNotAlert() {
        var g = GuardMachine(); g.start(uptime: 0)
        // Owner walks out until 70 s, later than the 60 s delay.
        let a = run(&g, 0..<100) { ($0 < 70 ? .motion : .calm, false) }
        #expect(a.count == 1 && a[0].1 == .armed && a[0].0 >= 75)
    }

    @Test func alertsOnceThenRepeatsLater() {
        var g = GuardMachine(); g.start(uptime: 0)
        let a = run(&g, 0..<400) { ($0 >= 200 ? .motion : .calm, false) }
        let alerts = a.filter { $0.1 == .alert(certain: true) }.map(\.0)
        #expect(alerts == [201, 321])
    }

    @Test func endlessNoiseCannotPreventArming() {
        var g = GuardMachine(); g.start(uptime: 0)
        let a = run(&g, 0..<170) { _ in (.motion, false) }
        #expect(a.first?.1 == .armed && a.contains { $0.1 == .alert(certain: true) })
    }

    @Test func blindnessIsReportedAndNotTakenForQuiet() {
        var g = GuardMachine(); g.start(uptime: 0)
        let a = run(&g, 0..<300) { ((150..<200).contains($0) ? .noReading : .calm, false) }
        #expect(a.map(\.1) == [.armed, .blind, .sightRestored])
        #expect(a[1].0 == 170 && a[2].0 == 200)
        var short = GuardMachine(); short.start(uptime: 0)
        #expect(run(&short, 0..<300) { ((150..<160).contains($0) ? .noReading : .calm, false) }.map(\.1) == [.armed])
    }

    @Test func hintsAlertOnlyWhenAsked() {
        var g = GuardMachine(); g.start(uptime: 0)
        #expect(run(&g, 0..<200) { ($0 > 100 ? .unsure : .calm, $0 > 100) }.map(\.1) == [.armed])
        var c = GuardMachine.Config(); c.alertOnHint = true
        var h = GuardMachine(config: c); h.start(uptime: 0)
        #expect(run(&h, 0..<200) { ($0 > 100 ? .unsure : .calm, $0 > 100) }.map(\.1) == [.armed, .alert(certain: false)])
    }

    @Test func acknowledgeAndStop() {
        var g = GuardMachine(); g.start(uptime: 0)
        _ = run(&g, 0..<100) { ($0 > 90 ? .motion : .calm, false) }
        #expect({ if case .alarm = g.phase { true } else { false } }())
        g.acknowledge(uptime: 100)
        #expect(g.phase == .armed(since: 100))
        g.stop()
        #expect(g.phase == .off && run(&g, 100..<200) { _ in (.motion, false) }.isEmpty)
    }
}

@Suite struct DemoTests {
    @Test func everythingIsMarkedSimulated() {
        let d = DemoScript()
        for i in 0..<800 { #expect(d.evidence(at: Double(i) / 10, now: 5).allSatisfy { $0.simulated }) }
        #expect(DemoScript.plan(at: 0).simulated)
        #expect((0..<800).allSatisfy { i in d.subjects(at: Double(i) / 10, now: 0).allSatisfy { $0.outline.isEmpty } })
    }

    @Test func storyShowsCalmHintAndMotionThroughTheRealFusion() {
        var f = FusionEngine(simulated: true), g = EventGrouper(), seen: Set<HomeStatus> = [], named = false
        let d = DemoScript()
        for i in 0..<800 {
            let t = Double(i) / 10
            for (k, s) in d.states(at: t) { f.setState(k, s) }
            for e in d.evidence(at: t, now: t) { f.ingest(e, at: t); g.note(e) }
            let r = f.evaluate(at: t); seen.insert(r.status)
            #expect(r.simulated)
            if let e = g.update(r, at: t), e.subjects == [NamedSubject(.cat, .camera)] { named = true }
        }
        #expect(seen == [.calm, .unsure, .motion] && named)
    }

    @Test func storyMovesIntoAnotherHome() {
        let kitchen = PlanRoom(room: DemoScript.kitchen, outline: [[-3, 4], [-1, 4], [-1, 8], [-3, 8]])
        let d = DemoScript(plan: FloorPlan(rooms: [kitchen], scannedAt: 0, simulated: true))
        let path = stride(from: 30.0, to: 42, by: 0.5).flatMap { d.subjects(at: $0, now: 0) }.map { SIMD2($0.position.x, $0.position.z) }
        #expect(path.count == 24 && path.allSatisfy { kitchen.contains($0) })
        #expect(simd_distance(path.first!, path.last!) > 1.5)
        #expect(d.evidence(at: 35, now: 0).first { $0.kind == .camera }?.roomID == kitchen.id)
    }

    @Test func tiltedPlanIsTurnedStraight() {
        let base = DemoScript.plan(at: 0)
        var tilted = base
        tilted.rooms = base.rooms.map { r in PlanRoom(room: r.room, outline: r.outline.map { FloorPlan.rotate($0, 0.61) }) }
        let b = tilted.bounds(rotatedBy: tilted.screenRotation()), size = b.max - b.min
        // Original footprint is 8.4 x 6.6 m; whole-degree search leaves a little slack.
        #expect(abs(size.x - 8.4) < 0.15 && abs(size.y - 6.6) < 0.15)
        #expect(FloorPlan(rooms: [], scannedAt: 0).screenRotation() == 0 && FloorPlan(rooms: [], scannedAt: 0).isEmpty)
    }

    @Test func markedRoomWithoutOutlineContainsNothing() {
        let r = PlanRoom(room: Room(name: "Salon"), outline: [], mark: [1, 2])
        #expect(r.centre == [1, 2] && !r.contains([1, 2]))
    }

    @Test func planGeometry() {
        let p = DemoScript.plan(at: 0)
        #expect(p.room(at: [1, 1])?.name == "Salon" && p.room(at: [7, 1])?.name == "Mutfak")
        #expect(p.room(at: [4, 6])?.name == "Yatak odası" && p.room(at: [-1, 1]) == nil)
        #expect(simd_distance(p.rooms[0].centre, [2.6, 2.05]) < 1e-3)
        let d = DemoScript()
        #expect(stride(from: 30.0, to: 42, by: 0.5).allSatisfy { t in
            d.subjects(at: t, now: 0).allSatisfy { p.room(at: [$0.position.x, $0.position.z])?.name == "Salon" } })
    }
}
