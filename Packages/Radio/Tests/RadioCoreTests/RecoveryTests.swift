import Foundation
import Testing
import RadarKit
@testable import RadioCore

private typealias Emitter = RadioSimulator.Emitter

/// The whole way from packets to finished values, with a phone that lies still. `ids` can change a device's identifier.
private struct Rig {
    var sim: RadioSimulator
    let pipeline: RadioPipeline
    var book = RadioBook()
    var time = 0.0
    var log: [(t: Double, u: RadioUpdate)] = []
    var face = RadioFace(phase: .noEmitters)
    /// The identifier under which emitter i sends at a time; nil = its own.
    var identity: (Int, Double) -> UUID? = { _, _ in nil }
    var names: [String]
    var acceptsRenewals = true
    var phoneIsStill = true

    /// - Parameter own: how many of the emitters the user chose.
    init(_ emitters: [Emitter], events: [RadioSimulator.Event] = [], own: Int? = nil, names: [String]? = nil, seed: UInt64 = 1, start: Bool = true) {
        sim = RadioSimulator(emitters: emitters, events: events, seed: seed)
        self.names = names ?? emitters.indices.map { "Cihaz \($0)" }
        for i in 0..<(own ?? emitters.count) { book.save(RadioEmitter(id: emitters[i].id, advertisedName: self.names[i])) }
        pipeline = RadioPipeline(book: book)
        if start { pipeline.start(now: 0, keepsBaseline: false) }
    }

    mutating func run(until end: Double, motionProblem: Phrase? = nil) {
        while time < end {
            time += RadioPipeline.tickEvery
            if motionProblem == nil {
                for k in 0..<2 { pipeline.motion(SIMD3(phoneIsStill ? 0 : 0.3 * sin(time * 9), 0, -1), time: time - 0.2 + 0.1 * Double(k)) }
            }
            for p in sim.packets(until: time) {
                let i = sim.emitters.firstIndex { $0.id == p.id }!
                pipeline.ingest(RadioPacket(id: identity(i, p.time) ?? p.id, name: names[i], rssi: p.rssi, time: p.time))
            }
            let u = pipeline.tick(time, date: time, motionProblem: motionProblem)
            if let r = u.renewal, acceptsRenewals { accept(r) }
            if let f = u.face { face = f }
            log.append((time, u))
        }
    }
    mutating func accept(_ r: Renewal) { book.renew(r); pipeline.setBook(book, renewal: r, now: time) }
    var state: SensorState? { log.last?.u.state }
    func evidence(_ a: Double, _ b: Double) -> [Evidence] { log.filter { $0.t >= a && $0.t < b }.compactMap(\.u.evidence) }
}

private let speaker = Emitter(channels: [-60, -62, -66], rate: 4), tv = Emitter(channels: [-58, -61, -66], rate: 4), lamp = Emitter(channels: [-70, -69, -74], rate: 2.5, noise: 1)

// MARK: Learning ends (recovery-6)

@Test(arguments: UInt64(1)...6) func tooRarelyIsSaidAfterOneMinute(seed: UInt64) {
    var r = Rig([Emitter(channels: [-60, -62, -63], rate: 0.5)], seed: seed)
    r.run(until: 70)
    #expect(r.face.phase == .cannotLearn(.sparse))
    #expect(r.state == .paused(Phrase { RadioWording.pause(.cannotLearn(.sparse))! }))
    #expect(RadioWording.remedies(r.face.phase) == [.chooseDevices])
    r.run(until: 600)
    // Never back to "keep still" for nothing.
    #expect(r.log.filter { $0.t > 70 }.allSatisfy { if case .calibrating = $0.u.state { false } else { $0.u.evidence == nil } })
}

@Test func neverSteadyIsNamedAndItKeepsTrying() {
    // Somebody paces for five minutes, then sits down.
    var r = Rig([tv, lamp], events: [.body(start: 0, duration: 300, depth: 12, reach: [1, 1])], seed: 3)
    r.run(until: 110)
    #expect({ if case .calibrating = r.state { true } else { false } }())
    r.run(until: 140)
    #expect(r.face.phase == .cannotLearn(.unstable))
    #expect(RadioWording.remedies(r.face.phase) == [.learnAgain, .chooseDevices])
    r.run(until: 420)
    #expect(r.state == .running)
}

@Test func anotherDeviceEndsTheDeadEnd() {
    let rare = Emitter(channels: [-60, -62, -63], rate: 0.5)
    var r = Rig([rare, tv], own: 1)
    r.run(until: 80)
    #expect(r.face.phase == .cannotLearn(.sparse))
    r.book.save(RadioEmitter(id: tv.id, advertisedName: "TV"))
    r.pipeline.setBook(r.book)
    r.run(until: 90)
    #expect({ if case .calibrating = r.state { true } else { false } }())
    r.run(until: 160)
    #expect(r.state == .running && r.face.linksUsed == 1)
}

/// A device switched on in the middle of the quiet minute sends often enough; it only needs more time.
@Test func switchedOnLateIsNotCalledRare() {
    var r = Rig([tv], events: [.gap(start: 0, duration: 45)], seed: 5)
    r.run(until: 200)
    #expect(!r.log.contains { $0.u.face?.phase == .cannotLearn(.sparse) })
    #expect(r.state == .running)
}

@Test func addingADeviceDoesNotStopTheMeasurement() {
    var r = Rig([tv, speaker], own: 1, seed: 6)
    r.run(until: 90)
    #expect(r.state == .running)
    r.book.save(RadioEmitter(id: speaker.id, advertisedName: "Hoparlör"))
    r.pipeline.setBook(r.book)
    r.run(until: 220)
    #expect(r.log.filter { $0.t > 90 }.allSatisfy { $0.u.state == .running })
    #expect(r.face.linksUsed == 2)
    #expect(r.evidence(90, 220).allSatisfy { $0.motion < 0.5 })
}

// MARK: Rotating identifiers (device-9)

@Test func aNewIdentifierIsFollowedByItself() {
    var ok = 0, alarms = 0, quiet = 0.0
    for seed in UInt64(1)...20 {
        let new = UUID()
        var r = Rig([speaker], names: ["Salon hoparlörü"], seed: seed)
        r.identity = { _, t in t < 300 ? nil : new }
        r.run(until: 300)
        #expect(r.state == .running)
        r.run(until: 400)
        if r.book.emitters.map(\.id) == [new], r.book.emitters[0].renewals == 1, r.state == .running, r.face.linksUsed == 1 { ok += 1 }
        alarms += r.evidence(300, 400).filter { $0.motion >= 0.5 }.isEmpty ? 0 : 1
        quiet += (r.log.first { $0.t > 306 && $0.u.evidence != nil }?.t ?? 400) - 300
    }
    print("new identifier: measuring again in", ok, "of 20, after", (quiet / 20).rounded(), "s on average; false movement in", alarms)
    #expect(ok >= 19)
    #expect(alarms <= 1)
}

/// Every quarter of an hour, as many devices do, for three hours. The old code was blind for good after the first change.
@Test func threeHoursOfChangingIdentifiers() {
    let ids = (0..<13).map { _ in UUID() }
    var r = Rig([speaker, tv], seed: 9)
    r.identity = { i, t in i == 0 && t >= 900 ? ids[Int(t / 900)] : nil }
    r.run(until: 10_800)
    let both = r.log.filter { $0.t > 100 && $0.u.evidence != nil }.count
    print("three hours: a statement in", 100 * both / r.log.filter { $0.t > 100 }.count, "% of the ticks, identifiers changed", r.book.emitters[0].renewals, "times")
    #expect(r.book.emitters[0].renewals == 11)
    #expect(r.face.linksUsed == 2)
}

@Test func movementIsStillFoundUnderTheNewIdentifier() {
    var found = 0
    for seed in UInt64(1)...10 {
        let new = UUID()
        var r = Rig([speaker], events: [.body(start: 380, duration: 5, depth: 10, reach: [1])], seed: seed)
        r.identity = { _, t in t < 300 ? nil : new }
        r.run(until: 395)
        if r.evidence(379, 392).contains(where: { $0.motion >= 0.5 }) { found += 1 }
    }
    print("crossing after a new identifier: found", found, "of 10")
    #expect(found >= 8)
}

/// Unclear cases are asked, never decided.
@Test func unclearRenewalsAreAsked() throws {
    // Changed while the app was closed.
    let new = UUID()
    var r = Rig([speaker, tv], names: ["Hoparlör", "TV"], seed: 11)
    r.identity = { i, _ in i == 0 ? new : nil }
    r.run(until: 90)
    let q = try #require(r.face.question)
    #expect(q.old == speaker.id && q.new == new && r.book.emitter(speaker.id) != nil)
    r.accept(q)
    r.run(until: 240)
    #expect(r.face.linksUsed == 2 && r.face.question == nil && r.state == .running)

    // Another strength: moved, or the neighbour's. It cannot be heard at all before second 203.
    let other = Emitter(channels: [-80, -82, -86], rate: 4)
    var s = Rig([speaker, other], events: [.leaves(emitter: 0, at: 200), .step(emitter: 1, at: 0, change: [-60, -60, -60]), .step(emitter: 1, at: 203, change: [60, 60, 60])],
                own: 1, names: ["Hoparlör", "Hoparlör"], seed: 12)
    s.run(until: 240)
    #expect(s.book.emitters[0].renewals == 0)
    let asked = try #require(s.face.question)
    #expect(asked.level < -75)
    // "No" is remembered.
    s.pipeline.refuse(asked)
    s.run(until: 400)
    #expect(s.face.question == nil && s.book.emitters[0].id == speaker.id)
}

@Test func aNamesakeThatWasAlreadyThereIsNotTaken() {
    var r = Rig([speaker, tv, Emitter(channels: [-61, -62, -65], rate: 4)], events: [.leaves(emitter: 0, at: 200)], own: 2, names: ["Lamba", "TV", "Lamba"], seed: 13)
    r.run(until: 400)
    #expect(r.book.emitters.map(\.id) == [speaker.id, tv.id])
    #expect(r.log.allSatisfy { $0.u.renewal == nil && $0.u.face?.question == nil })
    #expect(r.face.rows[0].status == .missing)
}

@Test func twoLampsThatChangeTogetherAreAsked() {
    let a = UUID(), b = UUID()
    var r = Rig([speaker, tv], names: ["Lamba", "Lamba"], seed: 14)
    r.identity = { i, t in t < 200 ? nil : i == 0 ? a : b }
    r.run(until: 230)
    #expect(r.book.emitters.allSatisfy { $0.renewals == 0 })
    #expect(r.face.question != nil)
}

@Test func aKnownRotatingDeviceIsRecognisedAtTheNextStart() {
    let new = UUID()
    var r = Rig([speaker], names: ["Hoparlör"], seed: 15, start: false)
    r.book.save(RadioEmitter(id: speaker.id, advertisedName: "Hoparlör", renewals: 3, lastLevel: -62))
    r.pipeline.setBook(r.book)
    r.pipeline.start(now: 0, keepsBaseline: false)
    r.identity = { _, _ in new }
    r.run(until: 140)
    #expect(r.book.emitters[0].id == new && r.book.emitters[0].renewals == 4)
    #expect(r.state == .running)
}

// MARK: Phone, state, evidence

@Test func missingMotionSensorIsUnavailableWithItsReason() {
    let why = Phrase("Hareket izni kapalı.", "Motion access is off.")
    var r = Rig([tv, lamp])
    r.run(until: 100, motionProblem: why)
    #expect(r.state == .unavailable(why))
    #expect(r.log.allSatisfy { $0.u.evidence == nil })
}

@Test func samplesThatStopAreNotStillness() {
    var r = Rig([tv, lamp], seed: 16)
    r.run(until: 100)
    #expect(r.state == .running)
    // No sample, no reason either: the hub is trying to restart.
    for _ in 0..<20 {
        r.time += 0.2
        for p in r.sim.packets(until: r.time) { r.pipeline.ingest(RadioPacket(id: p.id, name: nil, rssi: p.rssi, time: p.time)) }
        r.log.append((r.time, r.pipeline.tick(r.time, date: r.time)))
    }
    #expect(r.state == .paused(Phrase { RadioWording.pause(.phoneUnknown)! }))
    #expect(r.log.last?.u.evidence == nil)
}

@Test func aPhoneInTheHandDoesNotMeasure() {
    var r = Rig([tv, lamp], seed: 17)
    r.run(until: 100)
    r.phoneIsStill = false
    r.run(until: 104)
    #expect(r.state == .paused(Phrase { RadioWording.pause(.phoneMoving)! }))
}

@Test func whenNothingIsLeftToMeasureWithItSaysWhatToDo() {
    // The device is moved; after a while it is out for good.
    var r = Rig([tv], events: [.step(emitter: 0, at: 100, change: [-9, -8, -10])], seed: 18)
    r.run(until: 400)
    #expect(r.face.phase == .nothingUsable)
    #expect(RadioWording.remedies(r.face.phase).first == .learnAgain)
}

@Test func stoppingAndStartingKeepsTheQuietRecording() {
    var r = Rig([tv, lamp], seed: 19)
    r.run(until: 100)
    r.pipeline.stop()
    r.pipeline.start(now: r.time, keepsBaseline: true)
    r.run(until: 125)
    #expect(r.state == .running)
}

@Test func quietScreenIsNotRedrawn() {
    var r = Rig([tv, lamp], seed: 20)
    r.run(until: 100)
    r.run(until: 220)
    let faces = r.log.filter { $0.t > 100 }.compactMap(\.u.face)
    let texts = zip(faces, faces.dropFirst()).filter { a, b in var x = a, y = b; x.rows = []; y.rows = []; return x != y }.count
    let rows = zip(faces, faces.dropFirst()).filter { $0.rows != $1.rows }.count
    print("two quiet minutes: text changed", texts, "times, device rows", rows, "times")
    #expect(texts <= 6)
    #expect(rows <= 125)
}

@Test func demoSpeaksBothLanguagesAndIsMarked() throws {
    let demo = RadioDemo()
    let updates = (0..<150).map { _ in demo.step(date: 7) }, evidence = updates.compactMap(\.evidence)
    #expect(updates.first?.state == .running)
    #expect(evidence.count > 140 && evidence.allSatisfy { $0.simulated && $0.time == 7 })
    let moving = try #require(evidence.first { $0.motion >= 0.5 && $0.roomID != nil })
    #expect(moving.detail.turkish.contains("Televizyon (Salon)"))
    #expect(moving.detail.english.contains("TV (Living room)"))
}

// MARK: Storage, picker, wording

@Test func booksFromVersion01AreStillRead() throws {
    let id = UUID(), room = UUID()
    let old = #"{"rooms":[{"id":"\#(room)","name":"Salon"}],"emitters":[{"id":"\#(id)","advertisedName":"[TV] X","label":"TV","roomID":"\#(room)"}]}"#
    let book = try JSONDecoder().decode(RadioBook.self, from: Data(old.utf8))
    #expect(book.emitter(id)?.title == "TV" && book.emitter(id)?.roomID == room && book.emitter(id)?.renewals == 0)
    #expect(try JSONDecoder().decode(RadioBook.self, from: JSONEncoder().encode(book)) == book)
}

@Test func renewalKeepsNameAndRoomAndNeverRevivesARemovedDevice() throws {
    var b = RadioBook()
    let added = b.addRoom("Salon"), room = try #require(added), old = UUID(), new = UUID()
    b.save(RadioEmitter(id: old, advertisedName: "x", label: "Hoparlör", roomID: room.id))
    let r = Renewal(old: old, new: new, level: -61)
    var gone = b; gone.removeEmitter(old)
    let revived = gone.renew(r), renewed = b.renew(r), again = b.renew(r)
    #expect(!revived && gone.emitters.isEmpty)
    #expect(renewed && !again)
    #expect(b.emitter(new)?.label == "Hoparlör" && b.emitter(new)?.roomID == room.id && b.emitter(new)?.lastLevel == -61)
}

@Test func thePickerWarnsAboutDevicesThatWorkBadly() {
    var c = CandidateList(rotating: ["Kolon"])
    let known = UUID(), rare = UUID()
    for i in 0..<50 {
        c.ingest(id: known, name: "Kolon", rssi: -55, time: Double(i) * 0.2)
        if i % 10 == 0 { c.ingest(id: rare, name: "Sensör", rssi: -55, time: Double(i) * 0.2) }
    }
    let list = c.list(now: 10)
    #expect(list.first { $0.id == known }?.note == .rotating && list.first { $0.id == rare }?.note == .sparse)
    #expect(list.allSatisfy { $0.isDoubtful && !RadioWording.warning($0).isEmpty })
}

@Test func everyTextHasBothLanguages() {
    let phases: [RadioPhase] = [.noEmitters, .phoneMoving, .phoneUnknown, .settling, .verifying, .noSignal, .interference, .cannotLearn(.sparse), .cannotLearn(.unstable), .nothingUsable]
    var texts = phases.map { p in Phrase { RadioWording.pause(p) ?? "" } }
    texts += [RadioCandidate.Note.weak, .sparse, .rotating, .portable].map { n in Phrase { RadioWording.note(n) ?? "" } }
    texts += RadioRemedy.allCases.map { r in Phrase { r.title } }
    let statuses: [LinkStatus] = [.learning, .active, .thin, .missing, .notHeard, .sparse, .unstable, .checking, .shifted]
    texts += statuses.map { s in
        let l = LinkReading(id: UUID(), status: s, disturbance: 0.1, z: nil, lastRSSI: -60, lastHeard: 0, rate: 3, score: 1, levels: [-60])
        return Phrase { RadioWording.status(l, now: 130) }
    }
    #expect(texts.allSatisfy { !$0.turkish.isEmpty && !$0.english.isEmpty && $0.turkish != $0.english })
    AppLanguage.using(.english) {
        var r = RadioReading(phase: .running, links: [])
        r.linksUsed = 1
        #expect(RadioWording.detail(r, book: RadioBook()) == "Quiet, watching 1 link")
        r.linksUsed = 2
        #expect(RadioWording.detail(r, book: RadioBook()) == "Quiet, watching 2 links")
        let l = LinkReading(id: UUID(), status: .missing, disturbance: nil, z: nil, lastRSSI: -60, lastHeard: 0, rate: 3, score: 1, levels: [-60])
        #expect(RadioWording.status(l, now: 130) == "Not heard for 2 min")
    }
}
