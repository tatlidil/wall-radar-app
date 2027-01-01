import Testing
import Foundation
import os
@testable import RadarKit

private final class FakeMotion: MotionSource, @unchecked Sendable {
    // Not a tuple: Swift would wrap the closure once more on every access, until the stack is full.
    private struct State { var handler: (@Sendable (MotionSample) -> Void)?; var log: [String] = [] }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let isBroken = OSAllocatedUnfairLock(initialState: Phrase?.none)
    var problem: Phrase? { get { isBroken.withLock { $0 } } set { isBroken.withLock { $0 = newValue } } }
    var needsPermission: Bool { problem != nil }
    var log: [String] { state.withLock { $0.log } }
    func start(rate: Double, _ handler: @escaping @Sendable (MotionSample) -> Void) { state.withLock { $0.handler = handler; $0.log.append("start \(Int(rate))") } }
    func change(rate: Double) { state.withLock { $0.log.append("rate \(Int(rate))") } }
    func stop() { state.withLock { $0.handler = nil; $0.log.append("stop") } }
    func send(_ t: Double) { state.withLock { $0.handler }?(MotionSample(time: t, gravity: [0, 0, -1], userAcceleration: .zero, rotationRate: .zero)) }
}
private final class Box: Sendable {
    private let times = OSAllocatedUnfairLock(initialState: [Double]())
    var all: [Double] { times.withLock { $0 } }
    func add(_ s: MotionSample) { times.withLock { $0.append(s.time) } }
}
private func serial() -> OperationQueue { let q = OperationQueue(); q.maxConcurrentOperationCount = 1; return q }
private func finish(_ q: OperationQueue) { q.waitUntilAllOperationsAreFinished() }
private func eventually(_ what: () -> Bool) async -> Bool {
    for _ in 0..<400 { if what() { return true }; try? await Task.sleep(for: .milliseconds(5)) }
    return what()
}

/// device-10, recovery-4
@Suite struct MotionHubTests {
    @Test func oneManagerServesEverybodyAtTheirOwnRate() async {
        let source = FakeMotion(), hub = MotionHub(source: source), fast = Box(), slow = Box(), q1 = serial(), q2 = serial()
        #expect(!hub.isDelivering)
        let a = hub.subscribe(rate: 10, queue: q1) { slow.add($0) }
        #expect(await eventually { source.log == ["start 10"] })
        let b = hub.subscribe(rate: 400, queue: q2) { fast.add($0) }
        #expect(await eventually { source.log == ["start 10", "rate 100"] })
        for i in 0..<1000 { source.send(5 + Double(i) / 100 + (i % 3 == 0 ? 0.002 : 0)) }
        finish(q1); finish(q2)
        #expect(fast.all.count == 1000 && fast.all == fast.all.sorted() && hub.isDelivering)
        #expect(abs(slow.all.count - 100) <= 1)
        #expect(zip(slow.all.dropFirst(), slow.all).allSatisfy { abs($0 - $1 - 0.1) < 0.011 })
        b.cancel()
        #expect(await eventually { source.log.last == "rate 10" })
        source.send(20); finish(q2)
        #expect(fast.all.count == 1000)
        a.cancel(); a.cancel()
        #expect(await eventually { source.log == ["start 10", "rate 100", "rate 10", "stop"] })
    }

    @Test func lettingGoOfTheSubscriptionEndsIt() async {
        let source = FakeMotion(), hub = MotionHub(source: source), box = Box()
        var held: MotionSubscription? = hub.subscribe(rate: 50, queue: serial()) { box.add($0) }
        #expect(await eventually { source.log == ["start 50"] })
        _ = held; held = nil
        #expect(await eventually { source.log == ["start 50", "stop"] })
    }

    @Test func silenceStartsItAgainButNotWithoutPermission() async {
        let source = FakeMotion(), hub = MotionHub(source: source, patience: 0.05, checkEvery: 0.01), box = Box()
        let s = hub.subscribe(rate: 100, queue: serial()) { box.add($0) }
        // At least: on a busy Mac another one may come between two looks.
        #expect(await eventually { source.log.filter { $0 == "start 100" }.count >= 3 })
        source.send(1)
        #expect(await eventually { box.all == [1] })
        source.problem = "Hareket izni kapalı."
        #expect(hub.problem == "Hareket izni kapalı.")
        try? await Task.sleep(for: .milliseconds(30))
        let before = source.log.count
        try? await Task.sleep(for: .milliseconds(300))
        #expect(source.log.count == before)
        s.cancel()
    }

    @Test func pausesBetweenRestartsGrow() {
        var w = Watchdog(patience: 3), at: [Double] = []
        w.started(at: 0)
        for t in stride(from: 0.0, to: 300, by: 1) where w.wantsRestart(at: t) { at.append(t) }
        #expect(at == [3, 9, 21, 45, 93, 153, 213, 273])
        w.fed(at: 300)
        #expect(!w.wantsRestart(at: 302) && w.wantsRestart(at: 303))
    }

    @Test(arguments: [(100.0, 50.0), (100, 30), (100, 7), (60, 50), (100, 99), (50, 50)]) func thinningKeepsTheRate(stream: Double, wanted: Double) {
        var p = Pace(rate: wanted), n = 0
        for i in 0..<Int(stream * 20) where p.takes(1000 + Double(i) / stream, spacing: 1 / stream) { n += 1 }
        #expect(abs(Double(n) / 20 - wanted) <= wanted * 0.06)
        // A hole and a clock that starts over do not stop it or make it catch up.
        var q = Pace(rate: 10); _ = q.takes(1000, spacing: 0.01)
        #expect(q.takes(1005, spacing: 0.01) && !q.takes(1005.05, spacing: 0.01) && q.takes(3, spacing: 0.01) && !q.takes(3.05, spacing: 0.01) && q.takes(3.1, spacing: 0.01))
    }
}

/// device-6, device-11, walk-5
@Suite struct AudioDeskTests {
    private final class FakeSession: AudioDesk.Session, @unchecked Sendable {
        struct Refused: Error {}
        var log: [String] = [], refuses: Set<AudioDesk.Owner> = []
        func set(for owner: AudioDesk.Owner) throws { if refuses.contains(owner) { throw Refused() }; log.append("\(owner)") }
        func close() { log.append("close") }
    }

    @Test func closesOnlyWhenTheLastOneHasLeft() throws {
        let s = FakeSession(), desk = AudioDesk(session: s)
        try desk.take(.contact); try desk.take(.sonar)
        #expect(desk.current == .sonar)
        desk.leave(.sonar)
        #expect(s.log == ["contact", "sonar", "contact"] && desk.current == .contact)
        desk.leave(.contact); desk.leave(.contact); desk.leave(.siren)
        #expect(s.log == ["contact", "sonar", "contact", "close"] && desk.current == nil)
    }

    @Test func aRetryOfTheWallSensorDoesNotSpoilTheSiren() throws {
        let s = FakeSession(), desk = AudioDesk(session: s)
        try desk.take(.contact); try desk.take(.siren)
        #expect(throws: AudioDesk.Busy(owner: .siren)) { try desk.take(.contact) }
        #expect(throws: AudioDesk.Busy(owner: .siren)) { try desk.take(.sonar) }
        desk.leave(.contact)
        #expect(s.log == ["contact", "siren"])
        desk.leave(.siren)
        #expect(s.log == ["contact", "siren", "close"])
        try desk.take(.contact); try desk.take(.contact)
        #expect(s.log.suffix(2) == ["contact", "contact"])
    }

    @Test func aRefusedOwnerHoldsNothing() throws {
        let s = FakeSession(), desk = AudioDesk(session: s)
        try desk.take(.contact); s.refuses = [.sonar]
        #expect(throws: FakeSession.Refused.self) { try desk.take(.sonar) }
        #expect(desk.current == .contact && s.log == ["contact", "contact"])
        s.refuses = [.contact]
        #expect(throws: FakeSession.Refused.self) { try desk.take(.contact) }
        desk.leave(.contact)
        #expect(s.log.last == "close" && desk.current == nil)
    }

    @Test func aFirstOwnerThatFailsLeavesNoSessionOpen() {
        let s = FakeSession(), desk = AudioDesk(session: s)
        s.refuses = [.sonar]
        #expect(throws: FakeSession.Refused.self) { try desk.take(.sonar) }
        #expect(s.log == ["close"] && desk.current == nil, "it may have been activated before it failed")
    }
}
