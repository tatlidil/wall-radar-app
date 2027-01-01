import Testing
import Foundation
import simd
import RadarKit
@testable import LinkCore

@Suite struct ViewerReadingTests {
    let ok = NodeStatus(camera: .running, light: .ok, heat: .normal, position: .local, floor: .found, hasLiDAR: false, analysisRate: 10)

    @Test func runningOnlyWithAFreshPicture() {
        let connected = LinkViewer.Phase.connected(roomName: "Salon")
        #expect(ViewerReading.state(phase: connected, status: ok, frameAge: 0.2) == .running)
        for (phase, status, age) in [(connected, ok, 3.0), (connected, ok, nil), (connected, nil, 0.1), (.connecting, ok, 0.1), (nil, ok, 0.1), (.wrongCode, ok, 0.1)] as [(LinkViewer.Phase?, NodeStatus?, Double?)] {
            #expect(ViewerReading.state(phase: phase, status: status, frameAge: age) != .running)
        }
        for camera in NodeStatus.Camera.allCases where camera != .running {
            var s = ok; s.camera = camera
            #expect(ViewerReading.state(phase: connected, status: s, frameAge: 0.1) != .running)
        }
    }

    @Test func darknessNeverMeansNobody() {
        var empty = sampleFrame(); empty.subjects = []; empty.unplaced = []; empty.time = 100
        #expect(ViewerReading.evidence(for: empty, status: ok, now: 100.1, roomID: nil).map(\.motion) == [0])
        var dark = ok; dark.light = .dark
        #expect(ViewerReading.evidence(for: empty, status: dark, now: 100.1, roomID: nil).isEmpty)
        #expect(ViewerReading.evidence(for: empty, status: ok, now: 103, roomID: nil).isEmpty)
        #expect(ViewerReading.state(phase: .connected(roomName: ""), status: dark, frameAge: 0.1) != .running)
    }

    @Test func leftAndRightAreTheRoomPhones() {
        var frame = sampleFrame()
        #expect(ViewerReading.relative(frame.subjects[0], in: frame) == SIMD2(1.25, 2.5))
        frame.cameraHeading = SIMD2(0, 1) // turned around: the same cat is now on the left, behind
        #expect(ViewerReading.relative(frame.subjects[0], in: frame) == SIMD2(-1.25, -2.5))
        #expect(ViewerReading.summary(frame) == "1 kişi, 1 kedi, 1 köpek")
        frame.subjects = []; frame.unplaced = []
        #expect(ViewerReading.summary(frame) == "Görünen yok")
    }

    @Test func evidenceNamesTheSubjectAndDropsOldOnes() {
        var frame = sampleFrame(); frame.time = 100
        frame.subjects[0].tracked.time = 100; frame.subjects[1].tracked.time = 98
        let evidence = ViewerReading.evidence(for: frame, status: ok, now: 100.2, roomID: nil)
        #expect(evidence.map(\.subject) == [.cat, .dog])
        #expect(evidence[0].detail == Phrase("Kedi, oda telefonuna 2,8 m", "Cat, 2.8 m from the room phone"))
        #expect(evidence.allSatisfy { $0.motion >= 0.5 && !$0.simulated && $0.range == nil })
        #expect(evidence[1].detail == Phrase("Köpek görünüyor, yeri ölçülemedi", "Dog in view, place not measured"))
    }

    /// signal-4: seen but not placed. Nothing about its movement was measured, so it is neither motion nor quiet.
    @Test(arguments: UnplacedSubject.Reason.allCases) func anUnplacedSubjectSaysNothingAboutMovement(reason: UnplacedSubject.Reason) {
        var frame = sampleFrame(); frame.time = 100; frame.subjects = []
        frame.unplaced = [UnplacedSubject(subject: .person, reason: reason)]
        let evidence = ViewerReading.evidence(for: frame, status: ok, now: 100.1, roomID: nil)
        #expect(evidence.map(\.subject) == [.person])
        #expect(evidence.map(\.motionMeasured) == [false])
    }

    @Test func aCrowdNeverHidesTheOneWhoMoves() {
        var frame = sampleFrame(); frame.time = 100; frame.unplaced = []
        frame.subjects = (0..<6).map { i in
            var item = sampleFrame().subjects[1]; item.tracked.id = UUID(); item.tracked.time = 100
            item.speed = i == 5 ? 1 : i == 4 ? nil : 0
            return item
        }
        let evidence = ViewerReading.evidence(for: frame, status: ok, now: 100.1, roomID: nil)
        #expect(evidence.count == 4 && evidence[0].motion == 1 && !evidence[1].motionMeasured)
    }

    /// signal-4 through the whole chain: somebody walks in full view while the floor is not found yet.
    @Test func walkingWithoutAFloorIsNeverCalledStill() {
        var tracker = SubjectTracker()
        for i in 0..<300 {
            let t = 100 + Double(i) * 0.1, c = camera(), p = SIMD3<Float>(sin(Float(i) * 0.1), 0, -3)
            var found: [Detection] = [], unplaced: [UnplacedSubject] = []
            let v = view(.person, at: p, height: 1.7, from: c)
            switch SubjectPlacer.place(v, camera: c, floor: nil, known: tracker.known(for: .person, box: v.box)) {
            case .success(let place): found = [Detection(subject: .person, confidence: 0.9, position: place.position, sigma: place.sigma, height: place.height, box: v.box)]
            case .failure(let error): unplaced = [UnplacedSubject(subject: .person, reason: error.reason)]
            }
            var frame = sampleFrame(); frame.time = t; frame.subjects = tracker.update(found, at: t); frame.unplaced = unplaced
            let evidence = ViewerReading.evidence(for: frame, status: ok, now: t, roomID: nil)
            #expect(!evidence.isEmpty && evidence.allSatisfy { !$0.motionMeasured })
        }
    }
}
