import Foundation
import RadarKit
import Testing
@testable import ContactCore

@Suite struct Readouts {
    private func readout(_ s: ContactSnapshot, _ state: SensorState = .running) -> ContactReadout { ContactReadout(state: state, snapshot: s) }

    /// walk-6: the answer first, the pitch in the line below.
    @Test func aStepLikeRhythmIsTheHeadline() {
        var rig = calibrated(seed: 61)
        rig.wall.steps(from: rig.time + 1, count: 8, cadence: 1.9, jitter: 0.01)
        rig.run(5.8)
        let r = readout(rig.now)
        #expect(r.value.turkish == "Adıma benzer ritim" && r.value.english == "Step-like rhythm" && r.tone == .motion)
        #expect(r.note.turkish.contains("8 darbe · dakikada 11") && r.note.turkish.contains("1,9 Hz"))
        #expect(r.note.english.contains("8 knocks · 11") && r.note.english.contains("1.9 Hz"))
        #expect(!r.source.isEmpty && r.limit.isEmpty)
    }

    @Test func aClockIsCalledAMachineAndNotMovement() {
        var rig = calibrated(seed: 62)
        rig.wall.steps(from: rig.time + 1, count: 25, cadence: 1, jitter: 0)
        rig.run(17)
        #expect(readout(rig.now).value.turkish == "Makine olabilir" && readout(rig.now).tone == .off)
    }

    @Test func aSingleKnockIsNoAnswer() {
        var rig = calibrated(seed: 63)
        rig.wall.thumps = [.init(time: rig.time + 1, vibration: 0.02, sound: 0.02)]
        rig.run(2.5)
        #expect(readout(rig.now).value.text == "Tek darbe" && readout(rig.now).tone == .unsure)
    }

    /// "Sakin" stands on the screen only where a check has shown that steps get through.
    @Test func quietIsCalmOnlyOnAProvenWall() {
        let rig = calibrated(seed: 64)
        #expect(readout(rig.now).value.text == "Sakin" && readout(rig.now).tone == .calm)
        rig.pipeline.wall = .untested
        #expect(readout(rig.now).value.text == "Emin değilim")
        #expect(readout(rig.now).note.english == "No knocks. It is not known whether steps can be heard through this wall.")
        rig.pipeline.wall = .failed(.deaf)
        #expect(readout(rig.now).note.turkish.contains("duvar testinde"))
    }

    /// Nothing changes on screen while nothing changes in the wall, although ten snapshots arrive every second.
    @Test func theTextStaysTheSameWhileNothingHappens() {
        var rig = calibrated(seed: 65), changes = 0, last: ContactReadout?
        rig.run(60) { s in
            let r = ContactReadout(state: .running, snapshot: s)
            if r != last { changes += 1; last = r }
        }
        #expect(changes <= 2)
    }

    @Test(arguments: [SensorState.idle, .calibrating(0.4), .paused(Phrase("a", "b")), .unavailable(Phrase("a", "b"))])
    func everyStateSpeaksBothLanguages(state: SensorState) {
        let r = readout(.empty, state)
        for p in [r.caption, r.value, r.note] { #expect(!p.isEmpty && p.turkish != p.english) }
        #expect(r.source.isEmpty && r.limit.isEmpty)
    }

    @Test func aSoundIsNamedInTheChosenLanguage() {
        let rig = calibrated(seed: 66), p = rig.now.evidence(at: 0, sound: .doorBell, simulated: false).detail
        #expect(p.turkish == "Darbe algılanmadı · kapı zili (ses)" && p.english == "No knocks detected · doorbell (sound)")
    }
}

/// Made-up sounds stayed in the real list when the demo ended.
@Suite struct DemoSounds {
    @Test func everyChangeEmptiesTheListInBothDirections() {
        var log = HouseholdSoundLog()
        let t = Date(timeIntervalSinceReferenceDate: 0)
        log.add(.dogBark, at: t)
        log.isDemo = false
        #expect(log.entries.count == 1, "no change")
        log.isDemo = true
        #expect(log.entries.isEmpty && log.latest(within: 60, of: t) == nil)
        let isNew = log.add(.catMeow, at: t, simulated: true)
        #expect(isNew && log.entries.count == 1)
        log.isDemo = false
        #expect(log.entries.isEmpty)
    }

    /// A result that was still under way when the mode changed.
    @Test func aLateSoundOfTheOtherModeIsRefused() {
        var log = HouseholdSoundLog()
        let simulated = log.add(.catMeow, at: .now, simulated: true)
        #expect(!simulated && log.entries.isEmpty)
        log.isDemo = true
        let real = log.add(.catMeow, at: .now)
        #expect(!real && log.entries.isEmpty)
    }

    @Test func oneBarkIsReportedOnce() {
        var log = HouseholdSoundLog()
        let t = Date(timeIntervalSinceReferenceDate: 0)
        let new = [(HouseholdSound.dogBark, 0.0), (.dogBark, 0.75), (.dog, 1.5), (.catMeow, 1.5), (.dogBark, 6)].map { log.add($0.0, at: t + $0.1) }
        #expect(new == [true, false, false, true, true])
    }
}
