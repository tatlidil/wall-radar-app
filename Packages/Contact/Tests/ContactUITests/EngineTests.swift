#if os(iOS)
import Combine
import Foundation
import RadarKit
import Testing
import ContactCore
@testable import ContactUI

/// The engine with made-up signals only: a real run would ask for the microphone.
@MainActor @Suite(.serialized) struct EngineTests {
    private func demo() -> ContactEngine { let e = ContactEngine(); e.isDemo = true; return e }
    private func wait(_ seconds: Double, until done: () -> Bool = { false }) async {
        for _ in 0..<Int(seconds * 20) { if done() { return }; try? await Task.sleep(for: .milliseconds(50)) }
    }
    private func check(_ place: String, felt: Int) -> WallCheck {
        WallCheck(place: place, tapsFelt: 3, tapsHeard: 3, stepsFelt: felt, stepsHeard: 0, falseFelt: 0, falseHeard: 0, noise: 0, peak: 0)
    }

    /// Made-up sounds stayed in the real list.
    @Test func soundsOfTheDemoEndWithTheDemo() async {
        let e = demo()
        var heard: [RecognisedSound] = []
        let bag = e.heard.sink { heard.append($0) }
        e.start()
        await wait(25) { !e.sounds.entries.isEmpty }
        #expect(!e.sounds.entries.isEmpty && heard.count == 1 && heard.allSatisfy(\.simulated))
        // Stopped first, as the shell does.
        e.stop()
        #expect(!e.isWanted && e.state == .idle)
        e.isDemo = false
        #expect(e.sounds.entries.isEmpty && !e.isWanted)
        bag.cancel()
    }

    /// smooth-9: only the trace follows every value.
    @Test func textsChangeFarLessOftenThanTheTrace() async {
        let e = demo()
        e.start()
        await wait(9) { e.state == .running }
        #expect(e.state == .running)
        var fast = 0, slow = 0, engine = 0, rows: [TrialRow] = []
        let bag: Set<AnyCancellable> = [e.live.objectWillChange.sink { fast += 1 }, e.face.objectWillChange.sink { slow += 1 },
                                        e.objectWillChange.sink { engine += 1 }, e.trialRows.sink { rows.append($0) }]
        await wait(8)
        e.stop()
        #expect(fast >= 50 && slow <= 24 && engine <= 6, "\(fast) \(slow) \(engine)")
        #expect(rows.count >= 50 && rows.allSatisfy { $0.simulated && $0.kind == .contact && $0.vibrationRMS != nil && $0.rate != nil })
        _ = bag
    }

    /// device-2
    @Test func theChosenSpotDecidesWhatIsKnown() async {
        let e = ContactEngine(), store = WallCheckStore(url: nil)
        defer { e.place = nil }
        e.place = nil
        e.checks = store
        #expect(e.check == nil)
        store.add(check("Salon", felt: 20))
        await wait(2) { e.check != nil }
        #expect(e.check?.isPassed == true)
        e.place = ""
        #expect(e.check == nil, "a new spot is unknown")
        e.place = "salon"
        #expect(e.check?.place == "Salon")
        store.add(check("Mutfak", felt: 0))
        await wait(0.3)
        #expect(e.check?.place == "Salon")
        store.delete(store.forPlace("Salon")!.id)
        await wait(2) { e.check == nil }
        #expect(e.check == nil)
    }

    @Test func aDemoCheckRunsToTheEndAndLeavesNothingBehind() async {
        let e = demo(), store = WallCheckStore(url: nil), m = WallCheckModel(engine: e, store: store)
        m.appear()
        await wait(40) { m.face.step == .briefing }
        #expect(m.face.step == .briefing && m.face.tapsFelt == 3 && m.face.tapsHeard == 3)
        m.travel = 1
        m.change { $0.start() }
        await wait(60) { m.face.step == .result }
        #expect(m.face.check?.isPassed == true && m.face.check?.simulated == true && m.face.advice == nil)
        m.save(); m.disappear()
        #expect(store.checks.isEmpty && !e.isWanted && e.state == .idle)
    }
}
#endif
