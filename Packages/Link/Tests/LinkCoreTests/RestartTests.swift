import Testing
import Foundation
import Network
import simd
import RadarKit
@testable import LinkCore

/// recovery-8: the agreement on one origin after either phone was restarted.
@Suite struct RestartTests {
    let map = Data("a scan".utf8)
    var scan: UUID { MapOffer.id(for: map) }

    @Test func aMapIsRecognisedByItsContent() throws {
        #expect(scan == MapOffer.id(for: map) && scan != MapOffer.id(for: Data("another scan".utf8)))
        #expect(try OutgoingMap(map).id == scan)
    }

    /// The viewer was closed and opened: nothing is agreed, and the room phone still reports in the scan's coordinates.
    @Test func aRestartedViewerFindsTheAgreementAgain() {
        var watch = AlignmentWatch(), gate = SpatialGate()
        let frame = sampleFrame(space: .shared(mapID: scan))
        func look(_ t: Double) -> AlignmentWatch.Finding { watch.look(at: frame.space, position: .shared, gate: gate, reliesOnMap: false, now: t) }
        // Until it is known which scan this phone has, nothing is claimed.
        #expect(look(0) == .nothing && gate.shared(frame) == nil)
        watch.scan = MapOffer.id(for: Data("a newer scan".utf8))
        #expect(look(1) == .nothing)
        watch.scan = scan
        #expect(look(2) == .recognised(scan))
        gate.acceptMap(scan)
        #expect(look(3) == .nothing && gate.shared(frame) != nil)
    }

    @Test func aRoomPhoneThatLostTheMapIsReportedAfterTwoSeconds() {
        var watch = AlignmentWatch(), gate = SpatialGate()
        watch.scan = scan; gate.acceptMap(scan)
        let space = SpatialFrame.local(epoch: UUID())
        func look(_ t: Double, _ p: NodeStatus.Position) -> AlignmentWatch.Finding { watch.look(at: space, position: p, gate: gate, reliesOnMap: true, now: t) }
        #expect(look(10, .local) == .nothing && look(11.9, .local) == .nothing)
        #expect(look(12.1, .local) == .lost)
        // With the map it kept it is still looking, which is something else.
        #expect(look(12.2, .relocalising) == .searching)
        let back = watch.look(at: .shared(mapID: scan), position: .shared, gate: gate, reliesOnMap: true, now: 13)
        #expect(back == .nothing)
        // The two seconds start anew.
        #expect(look(14, .local) == .nothing)
        watch.interrupted()
        #expect(look(17, .local) == .nothing)
    }

    @Test func twoMarkedPointsHoldForTheSameOriginAndScanOnly() throws {
        let epoch = UUID(), alignment = WorldAlignment(yaw: 0.4, translation: SIMD3(1, 0, 2), residual: 0.01)
        let kept = ManualAgreement(scan: scan, epoch: epoch, alignment: alignment)
        #expect(try JSONDecoder().decode(ManualAgreement.self, from: JSONEncoder().encode(kept)) == kept)
        var watch = AlignmentWatch()
        watch.remembered = kept; watch.scan = scan
        func look(_ e: UUID) -> AlignmentWatch.Finding { watch.look(at: .local(epoch: e), position: .local, gate: SpatialGate(), reliesOnMap: false, now: 0) }
        #expect(look(epoch) == .agreed(kept))
        #expect(look(UUID()) == .nothing)
        watch.scan = UUID()
        #expect(look(epoch) == .nothing)
        watch.scan = scan; watch.isDeclined = true
        #expect(look(epoch) == .nothing)
    }

    @Test func theRoomPhoneKeepsOneMapWithItsId() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RoomMapStore(folder: folder)
        #expect(store.load() == nil)
        try store.save(Data("old".utf8), id: UUID())
        try store.save(map, id: scan)
        let kept = try #require(RoomMapStore(folder: folder).load())
        #expect(kept.id == scan && Data(kept.map) == map)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["room.map"])
        store.delete()
        #expect(store.load() == nil)
    }
}

/// recovery-7
@Suite struct OtherPhoneTests {
    @Test func theCodeFieldComesBackOnlyWhenThePairedPhoneIsReallyMissing() {
        let paired = UUID(), other = UUID()
        var watch = OtherPhoneWatch()
        func waiting(_ announced: [UUID], _ t: Double, paired: UUID? = nil, connected: Bool = false) -> Bool {
            watch.isWaiting(paired: paired, announced: announced, isConnected: connected, now: t)
        }
        #expect(!waiting([other], 0, paired: paired) && !waiting([other], 4.9, paired: paired))
        #expect(waiting([other], 5, paired: paired))
        #expect(!waiting([other, paired], 6, paired: paired) && !waiting([other], 7, paired: paired))
        watch = OtherPhoneWatch()
        #expect(!waiting([other], 0) && !waiting([other], 60))
        #expect(!waiting([], 70, paired: paired) && !waiting([], 140, paired: paired))
        #expect(!waiting([other], 150, paired: paired, connected: true) && !waiting([other], 220, paired: paired, connected: true))
    }

    @Test func anotherAppVersionIsNoticedInsteadOfSearchedForForever() {
        let ad = LinkAdvertisement(deviceID: UUID(), salt: PairingKey.newSalt())
        var txt = ad.txt
        #expect(!LinkAdvertisement.isOtherVersion(txt))
        txt["v"] = "3"
        #expect(LinkAdvertisement(txt: txt) == nil && LinkAdvertisement.isOtherVersion(txt))
        txt["v"] = "x"
        #expect(!LinkAdvertisement.isOtherVersion(txt))
    }
}

/// The camera through to the pet journal, fed like in the app: twice a second, every Evidence.
@MainActor @Suite struct PetSightingTests {
    static let dim = NodeStatus(camera: .running, light: .dim, heat: .normal, position: .local, floor: .guessed, hasLiDAR: false, analysisRate: 10)

    static func pet(_ s: Subject = .cat, confidence: Float, speed: Float? = 0, at t: Double) -> PlacedSubject {
        PlacedSubject(tracked: TrackedSubject(subject: s, position: SIMD3(1, 0, -2), height: 0.3, outline: [], time: t, confidence: confidence), width: 0.4, speed: speed)
    }
    static func frame(_ t: Double, _ subjects: [PlacedSubject], _ unplaced: [UnplacedSubject] = []) -> SubjectFrame {
        var f = sampleFrame(); f.time = t; f.subjects = subjects; f.unplaced = unplaced; return f
    }

    @Test func aSleepingCatInTheEveningIsRecordedAndStaysCalm() {
        let journal = PetJournal(url: nil)
        // Recognised with 0.6, floor not confirmed, poor light.
        for i in 0..<240 {
            let t = 1000 + Double(i) * 0.5
            for e in ViewerReading.evidence(for: Self.frame(t, [Self.pet(confidence: 0.6 * NodePolicy.guessedFloorWeight, at: t)]), status: Self.dim, now: t, roomID: nil) {
                #expect(e.motionMeasured && e.motion == 0.5 && !e.showsMotion)
                // What was poorly seen proves as little as before.
                #expect(abs((e.quietConfidence ?? 1) - 0.216) < 0.001)
                journal.note(e)
            }
        }
        #expect(journal.moments.count == 1)
        #expect(journal.moments.first.map { $0.subject == .cat && $0.source == .camera && $0.count == 1 && $0.duration > 119 } == true)
    }

    @Test func aBoostedPetNeverMakesACertainMovementAlone() {
        var fusion = FusionEngine()
        fusion.setState(.camera, .running)
        for i in 0..<40 {
            let t = 1000 + Double(i) * 0.5
            for e in ViewerReading.evidence(for: Self.frame(t, [Self.pet(confidence: 0.5, speed: 1, at: t)]), status: Self.dim, now: t, roomID: nil) { fusion.ingest(e, at: t) }
            #expect(fusion.evaluate(at: t).status != .motion)
        }
    }

    @Test func aCatInACrowdOfWalkersIsStillReported() {
        let people = (0..<6).map { _ in PlacedSubject(tracked: TrackedSubject(subject: .person, position: .zero, height: 1.7, outline: [], time: 100, confidence: 0.9), width: nil, speed: 1) }
        let status = ViewerReadingTests().ok
        let placed = ViewerReading.evidence(for: Self.frame(100, people + [Self.pet(confidence: 0.8, at: 100)]), status: status, now: 100, roomID: nil)
        #expect(placed.count == 5 && placed.contains { $0.subject == .cat })
        let hidden = (0..<3).map { _ in UnplacedSubject(subject: .person, reason: .feetHidden) } + [UnplacedSubject(subject: .dog, reason: .feetHidden)]
        #expect(ViewerReading.evidence(for: Self.frame(100, [], hidden), status: status, now: 100, roomID: nil).contains { $0.subject == .dog })
    }

    /// Without a place the tracker has not checked it. One wrong image must not become "the cat was seen".
    @Test func anUnplacedPetIsBelievedOnlyAfterAWhile() {
        let journal = PetJournal(url: nil), cat = UnplacedSubject(subject: .cat, reason: .feetHidden)
        var memory = SightingMemory(), g = Seeded(9)
        func show(_ t: Double, _ seen: Bool) -> [Evidence] {
            let f = Self.frame(t, [], seen ? [cat] : [])
            memory.add(f)
            let all = ViewerReading.evidence(for: f, status: Self.dim, now: t, roomID: nil, steady: memory.steady)
            all.forEach { journal.note($0) }
            return all
        }
        // Wrong in 10 % of the images for ten minutes.
        for i in 0..<6000 {
            let wrong = Double.random(in: 0..<1, using: &g) < 0.1
            let all = show(1000 + Double(i) * 0.1, wrong)
            // Neither a cat nor "nobody".
            if wrong { #expect(all.isEmpty) }
        }
        #expect(journal.moments.isEmpty)
        var first: Double?
        for i in 0..<30 where !show(2000 + Double(i) * 0.1, true).isEmpty && first == nil { first = Double(i) * 0.1 }
        #expect((first ?? 9) < 1)
        #expect(journal.moments.count == 1)
    }

    @Test func aHotRoomPhoneWithFewImagesStillReportsAnUnplacedPet() {
        var memory = SightingMemory()
        for i in 0..<8 { memory.add(Self.frame(Double(i) * 0.25, [], [UnplacedSubject(subject: .dog, reason: .tooFar)])) }
        #expect(memory.steady == [.dog])
    }
}

@Suite struct LinkLanguageTests {
    @Test func theViewerSpeaksEnglish() {
        AppLanguage.using(.english) {
            var frame = sampleFrame()
            #expect(ViewerReading.summary(frame) == "1 person, 1 cat, 1 dog")
            frame.subjects += [frame.subjects[1], frame.subjects[0]]
            #expect(ViewerReading.summary(frame) == "2 people, 2 cats, 1 dog")
            frame.subjects = []; frame.unplaced = []
            #expect(ViewerReading.summary(frame) == "Nobody in view")
            #expect(ViewerReading.metres(2.84) == "2.8 m")
        }
        #expect(ViewerReading.metres(2.84) == "2,8 m")
    }

    @Test func everyStateIsSaidInBothLanguages() {
        var states: [SensorState] = [nil, .connecting, .retrying(.silence), .retrying(.goodbye(.stopped)), .retrying(.goodbye(.busy)), .retrying(.localNetworkDenied),
                                     .wrongCode, .refused(.versionMismatch), .connected(roomName: "")].map { ViewerReading.state(phase: $0, status: nil, frameAge: nil) }
        for camera in NodeStatus.Camera.allCases { states.append(ViewerReading.state(phase: .connected(roomName: ""), status: NodeStatus(camera: camera), frameAge: nil)) }
        for state in states {
            guard case .paused(let p) = state else { if case .unavailable(let p) = state { #expect(p.turkish != p.english) }; continue }
            #expect(!p.turkish.isEmpty && !p.english.isEmpty && p.turkish != p.english)
            let isASCII = p.english.allSatisfy { $0.isASCII || $0 == "’" }
            #expect(isASCII)
        }
    }

    /// Two phones may be set to different languages: nothing that is announced or sent carries one.
    @Test func whatIsSentHasNoLanguage() throws {
        let id = UUID(), salt = PairingKey.newSalt()
        func bytes(_ l: AppLanguage) throws -> [String] {
            try AppLanguage.using(l) {
                [LinkAdvertisement(deviceID: id, salt: salt).serviceName, LinkAdvertisement(deviceID: id, salt: salt).txt.dictionary.map { $0.key + $0.value }.sorted().joined()]
                    + (try CodecTests.all.map { try Codec.encode($0).base64EncodedString() })
            }
        }
        let turkish = try bytes(.turkish), english = try bytes(.english)
        #expect(turkish == english)
        let node = DiscoveredNode(id: id, salt: salt, endpoint: .hostPort(host: "127.0.0.1", port: 1))
        #expect(node.name.hasPrefix("Oda telefonu "))
        AppLanguage.using(.english) { #expect(node.name.hasPrefix("Room phone ")) }
    }
}
