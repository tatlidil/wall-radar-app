import Testing
import Foundation
@testable import RadarKit

/// Small seeded generator, so a failing run can be repeated.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func gauss() -> Double {
        let u = Double.random(in: 1e-12..<1, using: &self), v = Double.random(in: 0..<1, using: &self)
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}

/// Feeds a fusion engine with noisy sensors at 10 Hz and records what it said.
struct Rig {
    struct Source {
        var kind: SensorKind
        var confidence: Double
        var rate = 10.0
        var noise = 0.06
        var room: UUID?
        /// nil = sends nothing.
        var level: (Double) -> Double?
    }
    var fusion = FusionEngine()
    var rng = SeededRandom(7)
    var t0 = 1000.0
    var said: [(t: Double, r: FusedReading)] = []

    mutating func run(_ seconds: Double, _ sources: [Source]) {
        for s in sources { fusion.setState(s.kind, .running) }
        let start = said.last.map { $0.t + 0.1 } ?? 0
        for i in 0..<Int((seconds * 10).rounded()) {
            let t = start + Double(i) / 10
            for s in sources where i % max(1, Int((10 / s.rate).rounded())) == 0 {
                guard let level = s.level(t) else { continue }
                fusion.ingest(Evidence(kind: s.kind, time: t0 + t, motion: level + s.noise * rng.gauss(),
                                       confidence: s.confidence, detail: "", roomID: s.room), at: t0 + t)
            }
            said.append((t, fusion.evaluate(at: t0 + t)))
        }
    }
    func statuses(from a: Double = 0, to b: Double = .infinity) -> Set<HomeStatus> {
        Set(said.filter { $0.t >= a && $0.t < b }.map(\.r.status))
    }
    var changes: Int { zip(said, said.dropFirst()).filter { $0.r.status != $1.r.status }.count }
}

@Suite struct FusionTests {
    @Test func nothingIsNoReading() {
        var f = FusionEngine()
        let r = f.evaluate(at: 10)
        #expect(r.status == .noReading && r.age == nil && r.explanation == "Şu an çalışan sensör yok.")
    }

    @Test(arguments: 1...20) func quietRoomStaysCalmDespiteNoise(seed: Int) {
        var rig = Rig(); rig.rng = SeededRandom(UInt64(seed))
        rig.run(120, [.init(kind: .contact, confidence: 0.8, noise: 0.1) { _ in 0.18 },
                      .init(kind: .radio, confidence: 0.5, rate: 2, noise: 0.12) { _ in 0.2 }])
        #expect(rig.statuses(from: 6) == [.calm])
        #expect(!rig.said.contains { $0.r.status == .motion })
    }

    @Test(arguments: 1...20) func stepsGiveOneStableMotion(seed: Int) {
        var rig = Rig(); rig.rng = SeededRandom(UInt64(seed))
        // Steps at about 1.8 Hz: the level drops between the steps.
        rig.run(60, [.init(kind: .contact, confidence: 0.8) { t in
            guard (20..<40).contains(t) else { return 0.15 }
            return t.truncatingRemainder(dividingBy: 0.55) < 0.3 ? 0.9 : 0.35
        }])
        #expect(rig.said.first { $0.r.status == .motion }.map { $0.t < 24 } == true)
        #expect(rig.statuses(from: 24, to: 40) == [.motion])
        #expect(rig.said.last?.r.status == .calm)
        #expect(rig.changes <= 5)
    }

    @Test func weakSensorAloneIsNeverCertain() {
        var rig = Rig()
        rig.run(60, [.init(kind: .contact, confidence: 0.5) { _ in 1 }])
        #expect(rig.statuses() == [.unsure])
        #expect(rig.said.last?.r.hintsMotion == true && rig.said.last?.r.agreeing == [.contact])
        var quiet = Rig()
        quiet.run(60, [.init(kind: .contact, confidence: 0.5) { _ in 0.1 }])
        #expect(quiet.statuses() == [.unsure])
        #expect(quiet.said.last?.r.hintsMotion == false)
    }

    @Test func radioAloneIsNeverCertainEvenIfItClaimsFullConfidence() {
        for level in [0.05, 1.0] {
            var rig = Rig()
            rig.run(60, [.init(kind: .radio, confidence: 1) { _ in level }])
            #expect(rig.statuses() == [.unsure])
        }
    }

    @Test func twoAgreeingWeakSensorsAreEnough() {
        var rig = Rig()
        rig.run(20, [.init(kind: .contact, confidence: 0.5) { _ in 0.9 }, .init(kind: .radio, confidence: 0.5) { _ in 0.9 }])
        let r = rig.said.last!.r
        #expect(r.status == .motion && Set(r.agreeing) == [.contact, .radio])
        #expect(r.explanation == "Duvar ve Radyo aynı anda hareket gösteriyor.")
    }

    @Test func twoWeakHintsFromDifferentRoomsDoNotAddUp() {
        let a = UUID(), b = UUID()
        var rig = Rig()
        rig.run(20, [.init(kind: .contact, confidence: 0.5, room: a) { _ in 0.9 },
                     .init(kind: .radio, confidence: 0.5, room: b) { _ in 0.9 }])
        #expect(rig.statuses() == [.unsure])
        #expect(Set(rig.said.last!.r.roomIDs) == [a, b])
    }

    @Test func roomComesOnlyFromASensorThatNamesOne() {
        let salon = UUID()
        var rig = Rig()
        rig.run(10, [.init(kind: .camera, confidence: 0.9, room: salon) { _ in 0.9 },
                     .init(kind: .contact, confidence: 0.8) { _ in 0.9 }])
        #expect(rig.said.last?.r.roomIDs == [salon])
        var blind = Rig()
        blind.run(10, [.init(kind: .contact, confidence: 0.8) { _ in 0.9 }])
        #expect(blind.said.last?.r.roomIDs == [])
    }

    @Test func silentSensorBecomesNoReadingNotCalm() {
        var rig = Rig()
        rig.run(60, [.init(kind: .contact, confidence: 0.9) { $0 < 20 ? 0.1 : nil }])
        #expect(rig.statuses(from: 10, to: 20) == [.calm])
        #expect(rig.statuses(from: 25) == [.noReading])
        let last = rig.said.last!.r
        #expect(last.sensors.first?.verdict == .stale)
        #expect(last.age.map { $0 > 38 } == true)
        #expect(last.explanation == "Sensörden yeni veri gelmiyor.")
    }

    @Test func motionThatGoesSilentIsNotKept() {
        var rig = Rig()
        rig.run(30, [.init(kind: .contact, confidence: 0.9) { $0 < 10 ? 0.9 : nil }])
        #expect(rig.statuses(from: 5, to: 10) == [.motion])
        #expect(rig.statuses(from: 15) == [.noReading])
    }

    @Test func movedPhoneStopsCountingAtOnceAndSaysWhy() {
        var rig = Rig()
        rig.run(20, [.init(kind: .contact, confidence: 0.9) { _ in 0.1 }])
        #expect(rig.said.last?.r.status == .calm)
        rig.fusion.setState(.contact, .paused("Telefon hareket ediyor."))
        // Whatever the engine still sends while paused must not count.
        rig.fusion.ingest(Evidence(kind: .contact, time: rig.t0 + 20, motion: 1, confidence: 1, detail: ""), at: rig.t0 + 20)
        let r = rig.fusion.evaluate(at: rig.t0 + 20.1)
        #expect(r.status == .noReading && r.explanation == "Telefon hareket ediyor.")
    }

    @Test func calibrationIsShownAsNoReading() {
        var f = FusionEngine()
        f.setState(.contact, .calibrating(0.426))
        f.ingest(Evidence(kind: .contact, time: 1, motion: 0, confidence: 1, detail: ""), at: 1)
        let r = f.evaluate(at: 1)
        #expect(r.status == .noReading && r.explanation.contains("%42"))
    }

    @Test func oneSpikeDoesNotRaiseMotion() {
        var rig = Rig()
        rig.run(40, [.init(kind: .contact, confidence: 0.9) { abs($0 - 20) < 0.06 ? 1 : 0.1 }])
        #expect(!rig.statuses().contains(.motion))
        // The very first value after a gap may also be a spike.
        var f = FusionEngine()
        f.ingest(Evidence(kind: .contact, time: 100, motion: 1, confidence: 1, detail: ""), at: 100)
        #expect((0..<30).allSatisfy { f.evaluate(at: 100 + Double($0) / 10).status != .motion })
    }

    @Test func levelNearThresholdDoesNotFlicker() {
        var rig = Rig()
        rig.run(300, [.init(kind: .contact, confidence: 0.85, noise: 0.15) { _ in 0.55 }])
        #expect(rig.changes < 12, "changed \(rig.changes) times in 5 minutes")
    }

    @Test(arguments: 1...5) func motionThatWeakensIsHeldUntilItReallyEnds(seed: Int) {
        // Clear motion, then a level that would not be enough to enter: hysteresis keeps the status, no flicker.
        var rig = Rig(); rig.rng = SeededRandom(UInt64(seed))
        rig.run(180, [.init(kind: .contact, confidence: 0.85, noise: 0.08) { $0 < 10 ? 0.9 : $0 < 150 ? 0.54 : 0.1 }])
        #expect(rig.statuses(from: 5, to: 150) == [.motion])
        #expect(rig.said.last?.r.status == .calm)
    }

    @Test func quietSensorDoesNotVetoAStrongOne() {
        // The camera looks at another room; that is no argument against steps in the wall.
        var rig = Rig()
        rig.run(20, [.init(kind: .contact, confidence: 0.85) { _ in 0.9 }, .init(kind: .camera, confidence: 0.9) { _ in 0.05 }])
        let r = rig.said.last!.r
        #expect(r.status == .motion && r.agreeing == [.contact])
        #expect(r.sensors.first { $0.kind == .camera }?.verdict == .quiet)
    }

    @Test func weakHintAgainstStrongQuietIsUnsure() {
        var rig = Rig()
        rig.run(30, [.init(kind: .contact, confidence: 0.9) { _ in 0.1 }, .init(kind: .radio, confidence: 0.5) { _ in 0.9 }])
        #expect(rig.said.last?.r.status == .unsure && rig.said.last?.r.agreeing == [.radio])
    }

    /// The camera sends one value per subject, in this order, twice a second.
    private func camera(_ subjects: [(Subject, Double)], seconds: Int = 20) -> FusedReading {
        var f = FusionEngine(), r = FusedReading.none(at: 0)
        for i in 0..<(seconds * 2) {
            let t = 100 + Double(i) / 2
            for (s, m) in subjects { f.ingest(Evidence(kind: .camera, time: t - 0.1, motion: m, confidence: 0.85, detail: "", subject: s), at: t) }
            r = f.evaluate(at: t)
        }
        return r
    }

    @Test func sleepingCatIsSeenButCalm() {
        let r = camera([(.cat, 0.5)])
        #expect(r.status == .calm && r.seen == [NamedSubject(.cat, .camera)])
        #expect(r.explanation == "Kedi kamerada, kıpırdamıyor.")
    }

    @Test func movingCatBesideStillPersonIsMotionInEitherOrder() {
        for order in [[(Subject.cat, 0.9), (.person, 0.5)], [(.person, 0.5), (.cat, 0.9)]] {
            let r = camera(order)
            #expect(r.status == .motion && r.seen.count == 2 && r.agreeing == [.camera])
        }
    }

    @Test func seenSubjectIsForgottenWhenDataStops() {
        var f = FusionEngine()
        for i in 0..<20 { f.ingest(Evidence(kind: .camera, time: Double(i) / 2, motion: 0.9, confidence: 0.9, detail: "", subject: .person), at: Double(i) / 2) }
        #expect(f.evaluate(at: 10).seen == [NamedSubject(.person, .camera)])
        #expect(f.evaluate(at: 20).seen.isEmpty && f.evaluate(at: 20).status == .noReading)
    }

    @Test func simulatedAndRealNeverMix() {
        var live = FusionEngine(), demo = FusionEngine(simulated: true)
        for i in 0..<50 {
            let t = Double(i) / 10
            live.ingest(Evidence(kind: .camera, time: t, motion: 1, confidence: 1, detail: "", simulated: true), at: t)
            demo.ingest(Evidence(kind: .camera, time: t, motion: 1, confidence: 1, detail: ""), at: t)
        }
        #expect(live.evaluate(at: 5).status == .noReading)
        #expect(demo.evaluate(at: 5).status == .noReading)
    }

    @Test func scanIsNeverLive() {
        var f = FusionEngine()
        f.setState(.xray, .running)
        for i in 0..<50 { f.ingest(Evidence(kind: .xray, time: Double(i), motion: 1, confidence: 1, detail: ""), at: Double(i)) }
        let r = f.evaluate(at: 50)
        #expect(r.status == .noReading && r.sensors.isEmpty)
    }

    @Test func secondPhoneClockCannotMakeDataLookFresh() {
        var f = FusionEngine()
        f.ingest(Evidence(kind: .camera, time: 10_000, motion: 0, confidence: 1, detail: ""), at: 100)
        #expect(f.evaluate(at: 100).age == 0)
        #expect(f.evaluate(at: 110).status == .noReading)
    }

    @Test func badNumbersAreIgnored() {
        var f = FusionEngine()
        for v in [Double.nan, .infinity] {
            var e = Evidence(kind: .contact, time: 1, motion: 0.5, confidence: 1, detail: ""); e.motion = v
            f.ingest(e, at: 1)
        }
        #expect(f.evaluate(at: 1).status == .noReading)
    }

    @Test func clockSetBackStartsOver() {
        var rig = Rig()
        rig.run(20, [.init(kind: .contact, confidence: 0.9) { _ in 0.1 }])
        #expect(rig.fusion.evaluate(at: 0).status == .noReading)
    }

    @Test func noWordingEverClaimsAnEmptyHome() {
        for s in HomeStatus.allCases { #expect(!s.title.lowercased().contains("boş") && !s.title.lowercased().contains("kimse")) }
        var rig = Rig()
        rig.run(20, [.init(kind: .contact, confidence: 0.9) { _ in 0.1 }])
        #expect(rig.said.last!.r.explanation == "Algılanan hareket yok. Kıpırdamayan ya da çok hafif yürüyen biri fark edilmez.")
    }

    @Test func turkishHelpers() {
        #expect(Words.list([]) == "" && Words.list(["A"]) == "A" && Words.list(["A", "B", "C"]) == "A, B ve C")
        #expect(Words.ago(1) == "şimdi" && Words.ago(61) == "1 dk önce" && Words.ago(7300) == "2 sa önce")
        #expect(Words.duration(0) == "1 sn" && Words.duration(65) == "1 dk 5 sn" && Words.duration(3900) == "1 sa 5 dk")
    }

    // MARK: Contact: one knock, and a wall nobody has tried out

    /// What the wall sensor sends for one knock: 0.5 to 0.56, for 2.5 s.
    @Test(arguments: [0.5, 0.53, 0.56, 1]) func aSingleKnockIsAlwaysAHintAndNeverMore(motion: Double) {
        var f = FusionEngine(), said: Set<HomeStatus> = [], hinted = false
        for t in stride(from: 0.0, to: 30, by: 0.2) {
            let on = (15..<17.5).contains(t)
            f.ingest(Evidence(kind: .contact, time: t, motion: on ? motion : 0.1, confidence: 0.9, detail: "", isLone: on), at: t)
            let r = f.evaluate(at: t)
            said.insert(r.status); if r.hintsMotion { hinted = true }
        }
        #expect(!said.contains(.motion) && (hinted || motion < 0.53))
    }

    @Test func aSingleKnockAndASecondMethodMayDecide() {
        var f = FusionEngine()
        for t in stride(from: 0.0, to: 20, by: 0.2) {
            let on = t > 15
            f.ingest(Evidence(kind: .contact, time: t, motion: on ? 0.55 : 0.1, confidence: 0.9, detail: "", isLone: on), at: t)
            f.ingest(Evidence(kind: .radio, time: t, motion: on ? 0.9 : 0.1, confidence: 0.5, detail: ""), at: t)
            _ = f.evaluate(at: t)
        }
        #expect(f.evaluate(at: 20).status == .motion)
    }

    /// device-2. The radio beside it does not turn an untested wall into a calm home either.
    @Test(arguments: [false, true]) func silenceOfAnUntestedWallIsNotCalmAndSaysWhy(radio: Bool) {
        var f = FusionEngine(), said: Set<HomeStatus> = []
        for t in stride(from: 0.0, to: 60, by: 0.2) {
            f.ingest(Evidence(kind: .contact, time: t, motion: 0.1, confidence: 1, detail: Phrase("Bilinmiyor", "Not known"), quietConfidence: 0.1), at: t)
            if radio { f.ingest(Evidence(kind: .radio, time: t, motion: 0.1, confidence: 1, detail: "x"), at: t) }
            said.insert(f.evaluate(at: t).status)
        }
        let r = f.evaluate(at: 60)
        #expect(said == [.unsure] && !r.hintsMotion && r.canReachMotion)
        #expect(r.explanation == "Bilinmiyor.")
        #expect(AppLanguage.using(.english) { f.evaluate(at: 60).explanation } == "Not known.")
    }

    /// Never "Hareket" with "Duvar sessiz" below it.
    @Test func wordsFitTheVerdictWhileMovementDiesAway() {
        var f = FusionEngine(), both = 0
        f.setState(.contact, .running)
        for i in 0..<40 {
            let t = Double(i) / 4, moves = t < 5
            f.ingest(Evidence(kind: .contact, time: t, motion: moves ? 0.9 : 0.05, confidence: 0.9, detail: moves ? "3 adım" : "Duvar sessiz"), at: t)
            let s = f.evaluate(at: t).sensors[0]
            if s.verdict == .motion, !moves { both += 1 }
            #expect(s.verdict != .motion || s.detail != "Duvar sessiz")
        }
        #expect(both > 0)
    }

    /// "Radio shows movement" must not stand above a list in which radio is quiet.
    @Test func noSensorIsNamedAsMovingWhileItsRowSaysOtherwise() {
        var f = FusionEngine(), after = 0
        f.setState(.contact, .running); f.setState(.radio, .running)
        for i in 0..<240 {
            let t = Double(i) / 10, moves = t < 5
            f.ingest(Evidence(kind: .contact, time: t, motion: moves ? 0.9 : 0.05, confidence: 0.9, detail: ""), at: t)
            f.ingest(Evidence(kind: .radio, time: t, motion: moves ? 0.8 : 0.1, confidence: 0.8, detail: ""), at: t)
            let r = f.evaluate(at: t)
            guard r.status == .motion, !r.sensors.contains(where: { $0.verdict == .motion }) else { continue }
            after += 1
            #expect(r.explanation == "Hareket az önce kesildi.")
        }
        #expect(after > 0)
    }
}
