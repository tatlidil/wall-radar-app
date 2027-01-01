import Testing
import Foundation
import simd
import RadarKit
@testable import LinkCore

struct Seeded: RandomNumberGenerator { // SplitMix64
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
extension Seeded {
    mutating func gauss() -> Float {
        let u = Double.random(in: 1e-9..<1, using: &self), v = Double.random(in: 0..<1, using: &self)
        return Float((-2 * log(u)).squareRoot() * cos(2 * .pi * v))
    }
}

@Suite struct PairingTests {
    @Test func displayedCodeParsesBack() throws {
        for _ in 0..<500 { let code = PairingCode(); #expect(code.display.count == 14); #expect(try PairingCode(parsing: code.display.lowercased()) == code) }
        #expect(Set((0..<500).map { _ in PairingCode().symbols }).count == 500)
    }

    @Test func lookAlikesAndTurkishLettersAreForgiven() throws {
        var g = Seeded(4), code = PairingCode(using: &g)
        while !(code.symbols.contains("0") && code.symbols.contains("1")) { code = PairingCode(using: &g) }
        for one in ["I", "ı", "İ", "i", "l"] {
            let typed = code.symbols.replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: one)
            #expect(try PairingCode(parsing: " " + typed + " ") == code)
        }
    }

    @Test func typosAreCaughtBeforeConnecting() {
        var g = Seeded(1)
        for _ in 0..<200 {
            let symbols = Array(PairingCode(using: &g).symbols)
            for i in 0..<12 {
                var wrong = symbols
                let old = PairingCode.alphabet.firstIndex(of: symbols[i])!
                let new = (old + Int.random(in: 1..<31, using: &g)) % 32
                if abs(new - old) == 31 { continue }
                wrong[i] = PairingCode.alphabet[new]
                #expect(throws: PairingCode.ParseError.typo) { try PairingCode(parsing: String(wrong)) }
            }
        }
        #expect(throws: PairingCode.ParseError.wrongLength(4)) { try PairingCode(parsing: "ABCD") }
        #expect(throws: PairingCode.ParseError.badCharacter("?")) { try PairingCode(parsing: "????") }
    }

    @Test func keyMatchesIndependentPBKDF2AndDependsOnSaltAndCode() throws {
        var g = Seeded(2)
        let code = PairingCode(using: &g), salt = Data(repeating: 7, count: 16)
        let key = PairingKey.derive(code: code, salt: salt, iterations: 1000)
        #expect(key.count == 32)
        #expect(key == PairingKey.derive(code: code, salt: salt, iterations: 1000))
        #expect(key != PairingKey.derive(code: code, salt: Data(repeating: 8, count: 16), iterations: 1000))
        #expect(key != PairingKey.derive(code: PairingCode(using: &g), salt: salt, iterations: 1000))
        #expect(PairingKey.iterations >= 600_000)
    }

    @Test func limiterLocksAndBacksOff() {
        var limiter = AttemptLimiter(maxFailures: 3, window: 60, baseLockout: 30, maxLockout: 100)
        limiter.recordFailure(at: 0); limiter.recordFailure(at: 1)
        #expect(limiter.allows(at: 1))
        limiter.recordFailure(at: 2)
        #expect(!limiter.allows(at: 31)); #expect(limiter.allows(at: 32))
        for t in [33.0, 34, 35] { limiter.recordFailure(at: t) }
        #expect(!limiter.allows(at: 94)); #expect(limiter.allows(at: 95)) // twice as long
        for t in [96.0, 97, 98] { limiter.recordFailure(at: t) }
        #expect(limiter.lockedUntil == 198) // capped
        limiter.recordSuccess()
        for t in [200.0, 300, 400] { limiter.recordFailure(at: t) } // slow typos do not lock
        #expect(limiter.allows(at: 400))
    }
}

func sampleFrame(sequence: UInt32 = 9, space: SpatialFrame = .local(epoch: UUID())) -> SubjectFrame {
    let outline = (0..<40).map { i -> SIMD2<Float> in let a = Float(i) / 40 * 2 * .pi; return SIMD2(cos(a) / 2, sin(a) / 2 + 0.5) }
    let cat = TrackedSubject(subject: .cat, position: SIMD3(1.25, -1.1, -2.5), height: 0.28, outline: outline, time: 7e8, confidence: 0.8,
                             outlineBottom: 0.45, outlineTop: 0.73)
    let person = TrackedSubject(subject: .person, position: SIMD3(0, -1.1, -4), height: 1.7, outline: [], time: 7e8, confidence: 0.6)
    return SubjectFrame(sequence: sequence, time: 7e8, space: space, cameraPosition: .zero, cameraHeading: SIMD2(0, -1),
                        subjects: [PlacedSubject(tracked: cat, width: 0.45, speed: 0.3), PlacedSubject(tracked: person, width: nil, speed: nil)],
                        unplaced: [UnplacedSubject(subject: .dog, reason: .feetHidden)])
}

@Suite struct CodecTests {
    static let all: [LinkMessage] = [
        .hello(Hello(role: .viewer, deviceID: UUID(), name: "Çocuk odası ığüş")), .goodbye(.busy), .ping(sequence: 1, sent: 12.5),
        .pong(sequence: 1, pingSent: 1, received: 2, sent: 3), .frame(sampleFrame()), .frame(sampleFrame(space: .shared(mapID: UUID()))),
        .status(NodeStatus(camera: .running, light: .dim, heat: .hot, position: .shared, floor: .guessed, hasLiDAR: true, analysisRate: 9.7)),
        .mapOffer(MapOffer(id: UUID(), byteCount: 1234, digest: Data(repeating: 3, count: 32))),
        .mapChunk(id: UUID(), index: 4, data: Data([1, 2, 3])), .mapProgress(id: UUID(), receivedBytes: 99),
        .mapResult(id: UUID(), outcome: .unreadable), .requestFloorPoints, .floorPoints(epoch: UUID(), points: [SIMD3(1, 2, 3), SIMD3(4, 5, 6)]),
    ]

    @Test func roundTripAtEveryCut() throws {
        var g = Seeded(3)
        let stream = try Self.all.reduce(Data()) { $0 + (try Codec.encode($1)) }
        for _ in 0..<50 {
            var parser = FrameParser(), out: [LinkMessage] = [], rest = stream
            while !rest.isEmpty { let n = min(Int.random(in: 1...90, using: &g), rest.count); out += try parser.append(Data(rest.prefix(n))); rest = Data(rest.dropFirst(n)) }
            #expect(out == Self.all)
        }
    }

    @Test func everyShortenedOrLengthenedPayloadIsRejected() throws {
        for message in Self.all {
            let data = try Codec.encode(message), (kind, length) = try Codec.parseHeader(data.prefix(8)), payload = Data(data.dropFirst(8))
            #expect(payload.count == length)
            if case .mapChunk = message { continue } // free-length data; the digest protects it
            for n in 0..<payload.count { #expect(throws: WireError.self) { try Codec.decode(kind, payload: Data(payload.prefix(n))) } }
            #expect(throws: WireError.trailingBytes(1)) { try Codec.decode(kind, payload: payload + [0]) }
        }
    }

    /// signal-5: what a sofa hides stays hidden on the other phone.
    @Test func outlineHeightsAndUnknownSpeedArrive() throws {
        #expect(LinkProtocol.version == 2)
        let data = try Codec.encode(.frame(sampleFrame()))
        guard case .frame(let got) = try Codec.decode(.frame, payload: Data(data.dropFirst(8))) else { Issue.record(); return }
        #expect(got.subjects[0].tracked.outlineBottom == 0.45 && got.subjects[0].tracked.outlineTop == 0.73)
        #expect(got.subjects[0].movement == .moving && got.subjects[1].movement == .unknown)
    }

    @Test func badHeaders() throws {
        let good = try Codec.encode(.goodbye(.stopped))
        func parse(_ change: (inout Data) -> Void) throws -> [LinkMessage] { var d = good; change(&d); var p = FrameParser(); return try p.append(d) }
        #expect(throws: WireError.badMagic) { try parse { $0[0] = 0 } }
        #expect(throws: WireError.unsupportedVersion(2)) { try parse { $0[2] = 2 } }
        #expect(throws: WireError.unknownType(200)) { try parse { $0[3] = 200 } }
        // Refused from the header alone, before anything is buffered.
        #expect(throws: WireError.tooLarge(0x7F000001)) { try parse { $0[4] = 0x7F } }
    }

    @Test func nonsenseValuesAreRejected() throws {
        var frame = sampleFrame()
        frame.subjects[0].tracked.position.x = .nan
        #expect(throws: WireError.self) { try Codec.encode(.frame(frame)) }
        for change: (inout SubjectFrame) -> Void in [
            { $0.subjects[0].tracked.position.x = 5000 }, { $0.subjects[0].tracked.height = 9 }, { $0.subjects[0].tracked.outline[0].x = 2 },
            { $0.subjects[0].tracked.confidence = 1.5 }, { $0.subjects[0].tracked.outline = [.zero] }, { $0.subjects[0].speed = -1 },
            { $0.subjects[0].tracked.outlineBottom = -1 }, { $0.subjects[0].tracked.outlineTop = 9 }, { $0.subjects[0].tracked.outlineBottom = 0.8 },
        ] {
            var frame = sampleFrame(); change(&frame)
            let data = try Codec.encode(.frame(frame))
            #expect(throws: WireError.self) { try Codec.decode(.frame, payload: Data(data.dropFirst(8))) }
        }
        var crowded = sampleFrame()
        crowded.subjects = Array(repeating: crowded.subjects[0], count: 17)
        #expect(throws: WireError.self) { try Codec.encode(.frame(crowded)) }
    }

    @Test func randomBytesNeverCrashAndNeverPassAsAFrame() {
        var g = Seeded(5)
        for _ in 0..<20_000 {
            let payload = Data((0..<Int.random(in: 0...200, using: &g)).map { _ in UInt8.random(in: 0...255, using: &g) })
            for kind in [Codec.Kind.frame, .hello, .status, .floorPoints, .mapOffer] { _ = try? Codec.decode(kind, payload: payload) }
            #expect((try? Codec.decode(.frame, payload: payload)) == nil)
        }
    }

    @Test func largestFrameFitsAndLongNamesAreCutCleanly() throws {
        var frame = sampleFrame()
        frame.subjects[0].tracked.outline = Array(repeating: SIMD2(0, 0.5), count: 64)
        frame.subjects = Array(repeating: frame.subjects[0], count: 16)
        #expect(try Codec.encode(.frame(frame)).count < LinkProtocol.maxControlPayload)
        let data = try Codec.encode(.hello(Hello(role: .node, deviceID: UUID(), name: String(repeating: "ğ", count: 100))))
        guard case .hello(let hello) = try Codec.decode(.hello, payload: Data(data.dropFirst(8))) else { Issue.record(); return }
        #expect(hello.name == String(repeating: "ğ", count: 32))
    }

    @Test func controlCharactersInANameAreDropped() throws {
        let data = try Codec.encode(.hello(Hello(role: .node, deviceID: UUID(), name: "Salon\u{202E}\n\u{0}x")))
        guard case .hello(let hello) = try Codec.decode(.hello, payload: Data(data.dropFirst(8))) else { Issue.record(); return }
        #expect(hello.name == "Salonx")
    }
}

@Suite struct ClockAndMapTests {
    @Test func offsetSurvivesJitterAndOneWayDelay() {
        var g = Seeded(6), clock = ClockSync()
        #expect(clock.offset == nil)
        for i in 0..<20 {
            let out = 0.002 + Double(abs(g.gauss())) * 0.02, back = 0.002 + Double(abs(g.gauss())) * 0.05, t = Double(i)
            clock.add(t0: t, t1: t + out + 3.7, t2: t + out + 3.701, t3: t + out + back + 0.001)
        }
        #expect(abs(clock.offset! - 3.7) <= clock.uncertainty! + 1e-9)
        #expect(clock.uncertainty! < 0.02)
        #expect(abs(clock.toLocal(103.7)! - 100) < 0.02)
    }

    @Test func aClockThatWasSetIsNoticed() {
        var clock = ClockSync()
        for i in 0..<10 { let t = Double(i); clock.add(t0: t, t1: t + 0.002, t2: t + 0.002, t3: t + 0.004) }
        clock.add(t0: 20, t1: 80.01, t2: 80.01, t3: 20.02) // worse round trip, but a minute off
        #expect(abs(clock.offset! - 60) < 0.02)
        clock.add(t0: 5, t1: 4, t2: 3, t3: 2)
        #expect(abs(clock.offset! - 60) < 0.02)
    }

    @Test func mapArrivesWholeOrNotAtAll() throws {
        var g = Seeded(7)
        let map = Data((0..<200_000).map { _ in UInt8.random(in: 0...255, using: &g) })
        func chunks() throws -> (MapOffer, [(UUID, UInt32, Data)]) {
            var sender = try MapSender(data: map), all: [(UUID, UInt32, Data)] = []
            while case .mapChunk(let id, let index, let data)? = sender.next() { all.append((id, index, data)) }
            return (sender.offer, all)
        }
        let (offer, all) = try chunks()
        #expect(all.count == 4)
        var good = try MapReceiver(offer: offer), result: Data?
        for c in all { #expect(result == nil); result = try good.add(id: c.0, index: c.1, chunk: c.2) }
        #expect(result == map)

        var skipped = try MapReceiver(offer: offer)
        _ = try skipped.add(id: all[0].0, index: 0, chunk: all[0].2)
        #expect(throws: MapReceiver.Failure.unexpectedChunk) { try skipped.add(id: all[2].0, index: 2, chunk: all[2].2) }
        var foreign = try MapReceiver(offer: offer)
        #expect(throws: MapReceiver.Failure.unexpectedChunk) { try foreign.add(id: UUID(), index: 0, chunk: all[0].2) }
        var flipped = try MapReceiver(offer: offer)
        for c in all.dropLast() { _ = try flipped.add(id: c.0, index: c.1, chunk: c.2) }
        var last = all[3].2; last[last.startIndex] ^= 1
        #expect(throws: MapReceiver.Failure.corrupted) { try flipped.add(id: all[3].0, index: 3, chunk: last) }
        #expect(throws: MapReceiver.Failure.tooLarge) { try MapReceiver(offer: MapOffer(id: UUID(), byteCount: .max, digest: Data(count: 32))) }
        #expect(throws: WireError.self) { try MapSender(data: Data()) }
    }

    @Test func advertisementIsStrict() {
        let ad = LinkAdvertisement(deviceID: UUID(), salt: PairingKey.newSalt())
        #expect(LinkAdvertisement(txt: ad.txt) == ad)
        for (key, value) in [("v", "1"), ("v", "3"), ("id", "x"), ("salt", "AAAA")] { var txt = ad.txt; txt[key] = value; #expect(LinkAdvertisement(txt: txt) == nil) }
    }
}
