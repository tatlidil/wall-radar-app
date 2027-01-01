import Foundation
import Testing
import RadarKit
@testable import RadioCore

private let home: [RadioSimulator.Emitter] = [
    .init(channels: [-58, -61, -66], rate: 4),
    .init(channels: [-70, -69, -74], rate: 2.5, noise: 1.0),
    .init(channels: [-63, -63.5, -64], rate: 3),
    .init(channels: [-77, -83, -79], rate: 1.6, noise: 1.2),
]

// The limits below are regression floors for this simulator. They are not accuracy figures for a real home.

/// Runs simulator and detector side by side at 5 Hz.
private struct Bench {
    var sim: RadioSimulator
    let detector: RadioDetector
    var time = 0.0
    var log: [(t: Double, r: RadioReading)] = []

    init(_ emitters: [RadioSimulator.Emitter] = home, _ events: [RadioSimulator.Event] = [], seed: UInt64, config: RadioConfig = .init()) {
        sim = RadioSimulator(emitters: emitters, events: events, seed: seed)
        detector = RadioDetector(config: config)
        detector.setEmitters(emitters.map(\.id))
    }
    mutating func run(until end: Double) {
        while time < end {
            time += 0.2
            for p in sim.packets(until: time) { detector.ingest(id: p.id, rssi: p.rssi, time: p.time) }
            log.append((time, detector.tick(time)))
        }
    }
    /// Detection intervals.
    var events: [(start: Double, end: Double)] {
        var out: [(Double, Double)] = [], on: Double?
        for (t, r) in log {
            if r.detected, on == nil { on = t }
            if !r.detected, let s = on { out.append((s, t)); on = nil }
        }
        if let s = on { out.append((s, time)) }
        return out
    }
    func share(_ a: Double, _ b: Double) -> Double {
        let s = log.filter { $0.t >= a && $0.t < b }
        return Double(s.filter(\.r.detected).count) / Double(max(s.count, 1))
    }
    var last: RadioReading { log.last!.r }
    func link(_ i: Int) -> LinkReading { last.links[i] }
}

// MARK: Level model

@Test func findsTheThreeChannelLevels() throws {
    var rng = SplitMix(state: 3)
    let v = (0..<240).map { i in ([-58.0, -63, -69][i % 3] + 0.8 * rng.normal()).rounded() }
    let m = try #require(LevelModel.fit(v, maxLevels: 3, minSigma: 0.7))
    #expect(m.levels.count == 3)
    for (a, b) in zip(m.levels, [-69.0, -63, -58]) { #expect(abs(a - b) < 0.5) }
    #expect(m.sigma < 1.2)
}

@Test func doesNotInventLevels() throws {
    var rng = SplitMix(state: 4)
    let m = try #require(LevelModel.fit((0..<240).map { _ in (-60 + 1.0 * rng.normal()).rounded() }, maxLevels: 3, minSigma: 0.7))
    #expect(m.levels.count == 1)
}

/// The reason for the level model: the same body effect stands out more than with a single mean.
@Test func levelModelBeatsPlainVariance() {
    func hits(_ levels: Int) -> Int {
        var c = RadioConfig(); c.maxLevels = levels; c.maxQuietSigma = 20
        return (0..<20).filter { seed in
            var b = Bench([.init(channels: [-55, -61, -67], rate: 3)], [.body(start: 90, duration: 4, depth: 4, reach: [1])], seed: UInt64(seed), config: c)
            b.run(until: 100)
            return b.share(89, 100) > 0
        }.count
    }
    let three = hits(3), one = hits(1)
    print("levels: 3 ->", three, " 1 ->", one, "of 20")
    #expect(three >= 9)
    #expect(three >= one + 8)
}

// MARK: Quiet

/// Long version: RADIO_LONG=1 swift test -Xswiftc -O --filter quietHome
@Test func quietHomeStaysQuiet() {
    let long = ProcessInfo.processInfo.environment["RADIO_LONG"] != nil
    let homes = long ? 200 : 24, minutes = long ? 60.0 : 10
    var alarms = 0, calibrated = 0, hours = 0.0
    for seed in 0..<homes {
        var b = Bench(seed: UInt64(100 + seed))
        b.run(until: 60 + 60 * minutes)
        alarms += b.events.count; hours += minutes / 60
        if b.log.contains(where: { $0.t < 75 && $0.r.phase == .running }) { calibrated += 1 }
    }
    print("quiet:", alarms, "alarms in", hours, "simulated hours; calibrated in time:", calibrated, "/", homes)
    #expect(Double(alarms) <= 2 + 0.3 * hours)
    #expect(calibrated * 10 >= homes * 8)
}

@Test func motionStaysUnderHalfUnlessDetected() {
    var b = Bench(home, [.body(start: 100, duration: 4, depth: 9, reach: [1, 1, 1, 1])], seed: 5)
    b.run(until: 130)
    #expect(b.log.allSatisfy { $0.r.detected ? $0.r.motion >= 0.5 : $0.r.motion < 0.5 })
    #expect(b.log.contains { $0.r.detected })
}

// MARK: Crossings

/// Somebody blocks the path to one well-heard device.
@Test func oneCrossingIsFoundOnTheRightLink() {
    var found = 0, right = 0, extra = 0, faint = 0
    for seed in 0..<30 {
        var b = Bench(home, [.body(start: 90, duration: 3, depth: 10, reach: [1, 0.2, 0.1, 0])], seed: UInt64(200 + seed))
        b.run(until: 120)
        let hit = b.events.filter { $0.start > 89.5 && $0.start < 98 }
        extra += b.events.count - hit.count
        if !hit.isEmpty { found += 1 }
        let names = b.log.filter(\.r.detected).compactMap(\.r.strongest)
        if !names.isEmpty, names.filter({ $0 == home[0].id }).count * 10 > names.count * 8 { right += 1 }
        // Not asserted, printed so nobody forgets: one short, weaker pass on one slow link is mostly missed.
        var f = Bench(home, [.body(start: 90, duration: 2.5, depth: 6, reach: [0.1, 1, 0.15, 0])], seed: UInt64(200 + seed))
        f.run(until: 105)
        if f.share(89, 105) > 0 { faint += 1 }
    }
    print("one crossing: found", found, "right link", right, "extra", extra, "of 30; faint pass on one slow link:", faint, "of 30")
    #expect(found >= 18)
    #expect(right * 10 >= found * 9)
    #expect(extra <= 2)
}

@Test func crossingNearThePhoneDisturbsAllLinks() {
    var found = 0
    for seed in 0..<30 {
        var b = Bench(home, [.body(start: 150, duration: 3, depth: 6, reach: [1, 1, 1, 1])], seed: UInt64(250 + seed))
        b.run(until: 160)
        if b.share(149.5, 158) > 0 { found += 1 }
    }
    print("near the phone: found", found, "of 30")
    #expect(found >= 27)
}

@Test func severalCrossingsAreSeparate() {
    let starts = [150.0, 180, 210, 240, 270]
    var found = 0
    for seed in 0..<10 {
        var b = Bench(home, starts.map { .body(start: $0, duration: 4, depth: 8, reach: [1, 0.8, 0.5, 0.2]) }, seed: UInt64(300 + seed))
        b.run(until: 300)
        found += starts.filter { s in b.events.contains { $0.start > s - 0.5 && $0.start < s + 6 && $0.end < s + 20 } }.count
    }
    print("several crossings:", found, "of 50")
    #expect(found >= 45)
}

@Test func weakPasserByOutsideIsNotReported() {
    var alarms = 0
    for seed in 0..<30 {
        var b = Bench(home, [.body(start: 150, duration: 5, depth: 1, reach: [0.6, 1, 0.3, 0.8])], seed: UInt64(400 + seed))
        b.run(until: 190)
        alarms += b.events.count
    }
    print("weak passer-by:", alarms, "of 30")
    #expect(alarms <= 3)
}

// MARK: Things that are not movement

@Test func interferenceBurstsAreNotMovement() {
    var alarms = 0, flagged = 0
    for seed in 0..<30 {
        let bursts = stride(from: 120.0, to: 300, by: 30).map { RadioSimulator.Event.interference(start: $0, duration: 8, loss: 0.65, garbled: 0.2) }
        var b = Bench(home, bursts, seed: UInt64(500 + seed))
        b.run(until: 310)
        alarms += b.events.count
        if b.log.contains(where: { $0.r.interference }) { flagged += 1 }
    }
    print("interference:", alarms, "alarms in 180 bursts, flagged in", flagged, "of 30 runs")
    #expect(alarms <= 5)
    #expect(flagged >= 27)
}

@Test func leavingEmitterIsDroppedWithoutAlarm() {
    for seed in 0..<10 {
        var b = Bench(home, [.leaves(emitter: 0, at: 120)], seed: UInt64(600 + seed))
        b.run(until: 180)
        #expect(b.events.isEmpty)
        #expect(b.link(0).status == .missing)
        #expect(b.link(0).disturbance == nil)
        #expect(b.last.phase == .running)
        #expect(b.last.linksUsed >= 2)
    }
}

@Test func nothingHeardIsNoSignalNotCalm() {
    var b = Bench(home, home.indices.map { .leaves(emitter: $0, at: 120) }, seed: 7)
    b.run(until: 140)
    #expect(b.last.phase == .noSignal)
    #expect(b.last.confidence == 0)
    var never = Bench(home, home.indices.map { .leaves(emitter: $0, at: 0) }, seed: 7)
    never.run(until: 80)
    #expect(never.last.phase == .noSignal)
}

@Test func gapInTheStreamIsNotMovement() {
    for seed in 0..<10 {
        var b = Bench(home, [.gap(start: 120, duration: 3), .gap(start: 150, duration: 12)], seed: UInt64(700 + seed))
        b.run(until: 200)
        #expect(b.events.isEmpty)
        #expect(b.last.phase == .running)
    }
}

@Test func movedEmitterIsTakenOutNotLearned() {
    var settled = 0
    for seed in 0..<10 {
        var b = Bench(home, [.step(emitter: 2, at: 150, change: [-7, -6, -7.5])], seed: UInt64(800 + seed))
        b.run(until: 149)
        let before = b.link(2).levels
        b.run(until: 400)
        #expect(b.share(150, 160) > 0.5)            // the change itself is reported
        #expect(b.share(180, 400) < 0.05)           // but not as movement that goes on
        let steady = b.log.filter { $0.t > 180 && $0.t < 235 }
        #expect(steady.filter { $0.r.links[2].levelChanged }.count * 10 > steady.count * 8)
        if b.link(2).status == .shifted, !b.last.detected { settled += 1 }
        for (x, y) in zip(before, b.link(2).levels) { #expect(abs(x - y) < 0.3) }
    }
    print("moved emitter taken out:", settled, "of 10")
    #expect(settled >= 9)
}

// MARK: Not movement: scan timing, a new steady level

/// Only the share of the time the phone listens to each channel changes (signal-7).
@Test func scanTimingIsNotMovement() {
    let changes: [(before: [Double], after: [Double])] = [
        ([0.6, 0.25, 0.15], [0.6, 0.25, 0.15]), ([0.6, 0.25, 0.15], [0.25, 0.25, 0.5]),
        ([0.6, 0.25, 0.15], [0.1, 0.3, 0.6]), ([0.7, 0.2, 0.1], [0.1, 0.1, 0.8]),
    ]
    let three: [RadioSimulator.Emitter] = [.init(channels: [-58, -61, -66]), .init(channels: [-70, -69, -74]), .init(channels: [-77, -83, -79])]
    for (before, after) in changes {
        var share = 0.0, events = 0
        for seed in 0..<8 {
            var b = Bench(three, [.scan(at: 0, shares: before), .scan(at: 120, shares: after)], seed: UInt64(1400 + seed))
            b.run(until: 390)
            share += b.share(120, 390) / 8; events += b.events.count
        }
        print("scan", before, "->", after, "detected", (share * 100).rounded(), "%,", events, "events in 8 runs")
        #expect(share < 0.01)
        #expect(events <= 2)
    }
}

/// Somebody sits down in a path or closes a door, then nobody moves (signal-9).
@Test func steadyNewLevelIsNotOngoingMovement() {
    for change in [[-7.0, -7, -7], [-4.5, -4.5, -4.5], [-3, -6, -4], [-3, 2, -5]] {
        var noticed = 0, late = 0.0, worst = 0.0, active = 0
        for seed in 0..<8 {
            var b = Bench(Array(home.prefix(3)), [.step(emitter: 0, at: 150, change: change)], seed: UInt64(1500 + seed))
            b.run(until: 400)
            if b.share(150, 162) > 0 { noticed += 1 }
            let after = b.log.filter { $0.t > 155 && $0.r.detected }.count
            late += Double(after) * 0.2 / 8; worst = max(worst, Double(after) * 0.2)
            if b.link(0).status == .active { active += 1 }
        }
        print("step", change, "noticed", noticed, "of 8; detected later than 5 s after it: mean", late.rounded(), "s, worst", worst.rounded(), "s; still active", active)
        #expect(noticed >= 7)
        #expect(late < 15)
        #expect(worst < 35)
        #expect(active <= 1)
    }
}

/// The new level is only a stand-in: whoever sat down is noticed again when getting up.
@Test func gettingUpAfterSittingIsFound() {
    var up = 0, resting = 0.0
    for seed in 0..<20 {
        var b = Bench(home, [.step(emitter: 0, at: 150, change: [-5, -7, -4]), .body(start: 195, duration: 4, depth: 8, reach: [1, 0.2, 0, 0])], seed: UInt64(1700 + seed))
        b.run(until: 205)
        resting += b.share(175, 195) / 20
        if b.share(195, 205) > 0 { up += 1 }
    }
    print("sitting, then getting up: found", up, "of 20; motion claimed while sitting", (resting * 100).rounded(), "%")
    #expect(up >= 16)
    #expect(resting < 0.1)
}

/// A busy band hides movement, so it must not look like a quiet reading (signal-10).
@Test func interferenceIsNotAReading() {
    var blind = 0, total = 0, back = 0
    for seed in 0..<10 {
        var b = Bench(home, [.interference(start: 100, duration: 80, loss: 0.65, garbled: 0.2), .body(start: 110, duration: 60, depth: 6, reach: [1, 1, 1, 1])],
                      seed: UInt64(1600 + seed))
        b.run(until: 200)
        let busy = b.log.filter { $0.t > 108 && $0.t < 180 }
        total += busy.count; blind += busy.filter { $0.r.phase != .running && $0.r.confidence == 0 && !$0.r.detected }.count
        if b.last.phase == .running { back += 1 }
        #expect(busy.allSatisfy { $0.r.phase != .running || !$0.r.interference })
    }
    print("busy band: blind for", blind, "of", total, "readings; running again in", back, "of 10")
    #expect(Double(blind) > 0.97 * Double(total))
    #expect(back == 10)
    // The irregular rhythm of advertisements alone must not look like a busy band.
    var quiet = 0
    for seed in 0..<10 {
        var b = Bench(seed: UInt64(1650 + seed))
        b.run(until: 400)
        quiet += b.log.filter(\.r.interference).count
    }
    #expect(quiet == 0)
}

// MARK: Baseline adaptation

@Test func longRealEventIsNotAbsorbed() {
    for seed in 0..<4 {
        var b = Bench(home, [.body(start: 120, duration: 600, depth: 6, reach: [1, 0.8, 0.5, 0.2])], seed: UInt64(900 + seed))
        b.run(until: 119)
        let before = b.last.links.map(\.levels)
        b.run(until: 715)
        let late = b.share(400, 715)
        #expect(late > 0.95, "seed \(seed): \(late)")
        for (x, y) in zip(before, b.last.links.map(\.levels)) where !x.isEmpty { for (p, q) in zip(x, y) { #expect(abs(p - q) < 0.3) } }
        b.run(until: 800)
        #expect(!b.last.detected)
    }
}

@Test func slowDriftIsFollowed() {
    func alarms(_ adapt: Bool) -> (Int, Double) {
        var c = RadioConfig(); if !adapt { c.driftTime = 1e12 }
        var n = 0, z = 0.0
        for seed in 0..<3 {
            var b = Bench(home, [.drift(perHour: -4)], seed: UInt64(1000 + seed), config: c)
            b.run(until: 2400)
            n += b.events.count; z += Stats.mean(b.log.suffix(1500).map(\.r.fusedZ)) / 3
        }
        return (n, z)
    }
    let with = alarms(true), without = alarms(false)
    print("drift: with", with, "without", without)
    #expect(with.0 <= 5)
    #expect(without.0 >= 10 * max(with.0, 1))
}

// MARK: Phone

@Test func movedPhonePausesAndLearnsAgain() {
    var b = Bench(home, [.phoneMoved(at: 101, change: [5, -6, -4])], seed: 11)
    b.run(until: 100)
    #expect(b.last.phase == .running)
    b.detector.phone(still: false, time: b.time)
    b.run(until: 105)
    #expect(b.last.phase == .phoneMoving)
    #expect(b.last.links.allSatisfy { $0.disturbance == nil })
    b.detector.phone(still: true, time: b.time)
    b.run(until: 240)
    #expect(b.log.contains { if case .calibrating = $0.r.phase { $0.t > 110 } else { false } })
    #expect(b.last.phase == .running)
    #expect(b.events.isEmpty)
}

/// No motion permission, no accelerometer: nothing may be learned or claimed, because the phone may be in a hand (ios-4).
@Test func unknownStillnessIsNotTakenForStill() {
    var b = Bench(home, [.phoneMoved(at: 60, change: [6, -7, 5]), .body(start: 20, duration: 200, depth: 8, reach: [1, 1, 1, 1])], seed: 12)
    b.detector.phone(still: nil, time: 0)
    b.run(until: 200)
    #expect(b.log.allSatisfy { $0.r.phase == .phoneUnknown && !$0.r.detected && $0.r.confidence == 0 && $0.r.motion == 0 })
    #expect(b.last.links.allSatisfy { $0.disturbance == nil && $0.levels.isEmpty })
    // Lost while running: stop at once, and check the old recording before trusting it again.
    var c = Bench(seed: 13)
    c.run(until: 100)
    #expect(c.last.phase == .running)
    c.detector.phone(still: nil, time: c.time)
    c.run(until: 101)
    #expect(c.last.phase == .phoneUnknown)
    c.detector.phone(still: true, time: c.time)
    c.run(until: 107)
    #expect(c.last.phase == .verifying)
    c.run(until: 250)
    #expect(c.last.phase == .running)
}

@Test func tapOnThePhoneKeepsTheBaseline() {
    var resumed = 0
    for seed in 0..<10 {
        var b = Bench(seed: UInt64(1200 + seed))
        b.run(until: 130)
        b.detector.phone(still: false, time: b.time)
        b.run(until: 131)
        b.detector.phone(still: true, time: b.time)
        b.run(until: 145)
        if b.last.phase == .running { resumed += 1 }
        #expect(b.events.isEmpty)
    }
    print("tap: resumed", resumed, "of 10")
    #expect(resumed >= 7)
}

@Test func stillnessGate() {
    var g = StillnessGate(), rng = SplitMix(state: 1)
    func noise(_ s: Double) -> SIMD3<Double> { SIMD3(rng.normal(), rng.normal(), rng.normal()) * s }
    for i in 0..<100 { g.add(SIMD3(0, 0, -1) + noise(0.002), time: Double(i) * 0.1) }
    #expect(g.isStill)
    for i in 100..<130 { g.add(SIMD3(0, 0, -1) + noise(0.05), time: Double(i) * 0.1) }
    #expect(!g.isStill)
    for i in 130..<170 { g.add(SIMD3(0, 0, -1) + noise(0.002), time: Double(i) * 0.1) }
    #expect(g.isStill)
    // Slow tilt, no shake.
    var sawMoving = false
    for i in 170..<250 { let a = Double(i - 170) * 0.01; if !g.add(SIMD3(sin(a), 0, -cos(a)), time: Double(i) * 0.1) { sawMoving = true } }
    #expect(sawMoving)
    // Sensor gap.
    let afterGap = g.add(SIMD3(0, 0, -1), time: 100)
    #expect(!afterGap)
}

// MARK: Calibration

@Test func calibrationWaitsForQuiet() {
    var waited = 0, stillFinds = 0
    for seed in 0..<10 {
        var b = Bench(home, [.body(start: 20, duration: 12, depth: 7, reach: [1, 1, 1, 1]), .body(start: 200, duration: 4, depth: 8, reach: [1, 0.8, 0.5, 0.2])], seed: UInt64(1300 + seed))
        b.run(until: 230)
        let start = b.log.first { $0.r.phase == .running }?.t ?? 999
        if start > 80, start < 130 { waited += 1 }
        if b.share(199, 212) > 0 { stillFinds += 1 }
    }
    print("contaminated calibration: waited", waited, "found later crossing", stillFinds, "of 10")
    #expect(waited >= 9)
    #expect(stillFinds >= 9)
}

@Test func carriedAndSparseEmittersAreRejected() {
    let e = home.prefix(1) + [.init(channels: [-60, -62, -63], rate: 3), .init(channels: [-60, -62, -63], rate: 0.3)]
    var b = Bench(Array(e), [.body(start: 0, duration: 1000, depth: 9, reach: [0, 1, 0])], seed: 21)
    b.run(until: 200)
    #expect(b.link(0).status == .active)
    #expect(b.link(1).status == .unstable)
    #expect(b.link(2).status == .sparse)
    #expect(b.last.linksUsed == 1)
    #expect(!b.last.detected)
}

@Test func invalidRSSIIsIgnored() {
    let id = UUID(), d = RadioDetector()
    d.setEmitters([id])
    for r in [127, 0, 20, -128] { d.ingest(id: id, rssi: r, time: 1) }
    #expect(d.tick(1).links[0].lastRSSI == nil)
    d.ingest(id: id, rssi: -60, time: 1)
    d.ingest(id: UUID(), rssi: -40, time: 1)
    #expect(d.tick(1).links.count == 1)
    #expect(d.tick(1).links[0].lastRSSI == -60)
}

@Test func usefulnessPrefersFastSteadyStrong() {
    let good = LinkBaseline.score(rate: 5, sigma: 0.9, median: -60)
    #expect(good > LinkBaseline.score(rate: 1, sigma: 0.9, median: -60))
    #expect(good > LinkBaseline.score(rate: 5, sigma: 2.4, median: -60))
    #expect(good > LinkBaseline.score(rate: 5, sigma: 0.9, median: -92))
}

@Test func withoutEmittersNothingIsClaimed() {
    let r = RadioDetector().tick(0)
    #expect(r.phase == .noEmitters && r.motion == 0 && r.confidence == 0)
}

// MARK: Picker, storage, wording

@Test func pickerSuggestsStrongSteadyDevices() {
    var c = CandidateList()
    let tv = UUID(), far = UUID(), phone = UUID(), old = UUID(), new = UUID()
    for i in 0..<50 {
        let t = Double(i) * 0.2
        c.ingest(id: tv, name: "Salon TV", rssi: -60, time: t)
        c.ingest(id: far, name: "Komşu TV", rssi: -88, time: t)
        c.ingest(id: phone, name: "Ayşe iPhone", rssi: -50, time: t)
        c.ingest(id: UUID(), name: nil, rssi: -40, time: t)
        c.ingest(id: t < 4 ? old : new, name: "Lamba", rssi: t >= 4 && t < 8 ? 127 : -55, time: t)
    }
    let list = c.list(now: 10)
    #expect(list.first?.id == tv)
    #expect(list.filter(\.suggested).map(\.id) == [tv])
    #expect(list.first { $0.id == far }?.note == .weak)
    #expect(list.first { $0.id == phone }?.note == .portable)
    #expect(list.first { $0.id == new }?.note == .rotating)
    let later = c.list(now: 60)
    #expect(later.isEmpty)
}

@Test func bookKeepsOnlyChosenDevices() throws {
    let name = "radio.tests.\(UUID())", d = try #require(UserDefaults(suiteName: name))
    defer { d.removePersistentDomain(forName: name) }
    var b = RadioBook()
    let empty = b.addRoom("  "), first = b.addRoom("Salon"), again = b.addRoom("salon")
    let room = try #require(first)
    #expect(empty == nil && again?.id == room.id && b.rooms.count == 1)
    b.save(RadioEmitter(id: UUID(), advertisedName: "[TV] X", label: "TV", roomID: room.id))
    b.store(in: d)
    #expect(RadioBook.load(from: d) == b)
    b.removeRoom(room.id)
    #expect(b.emitters[0].roomID == nil)
}

@Test func scannedRoomsReplaceRoomsOfTheSameName() throws {
    var b = RadioBook()
    let salon = b.addRoom("Salon"), id = UUID(), scanned = [Room(name: "salon"), Room(name: "Mutfak")]
    b.save(RadioEmitter(id: id, advertisedName: "TV", roomID: salon?.id))
    b.adopt(scanned)
    b.adopt(scanned)
    #expect(b.rooms == scanned)
    #expect(b.emitter(id)?.roomID == scanned[0].id)
}

@Test func wordingNamesThePathNotAPosition() throws {
    var book = RadioBook()
    let added = book.addRoom("Salon"), id = UUID()
    let room = try #require(added)
    book.save(RadioEmitter(id: id, advertisedName: "x", label: "TV", roomID: room.id))
    var r = RadioReading(phase: .running, links: [])
    r.linksUsed = 2
    #expect(RadioWording.detail(r, book: book) == "Sakin, 2 bağlantı izleniyor")
    r.detected = true; r.strongest = id
    #expect(RadioWording.detail(r, book: book) == "Telefon ile TV (Salon) arasındaki yolun yakınında hareket, 2 bağlantı izleniyor")
}

@Test func wordingClaimsNoQuietWithoutAMeasurement() {
    var l = LinkReading(id: UUID(), status: .active, disturbance: nil, z: nil, lastRSSI: -60, lastHeard: 0, rate: 3, score: 1, levels: [-60])
    #expect(RadioWording.status(l, now: 1) == "Şu an ölçülmüyor")
    l.disturbance = 0.1
    #expect(RadioWording.status(l, now: 1) == "Sakin")
    l.levelChanged = true
    #expect(RadioWording.status(l, now: 1) == "Düzeyi değişti, şu an sabit")
    var r = RadioReading(phase: .running, links: [l])
    r.linksUsed = 2; r.changed = l.id
    #expect(RadioWording.detail(r, book: RadioBook()) == "Sinyal düzeyi değişti, şu an dalgalanma yok, 2 bağlantı izleniyor")
    #expect(RadioWording.pause(.interference) == "Kablosuz trafik yoğun, şu an ölçemiyor")
    #expect(RadioWording.pause(.phoneUnknown) != nil && RadioWording.pause(.running) == nil)
}
