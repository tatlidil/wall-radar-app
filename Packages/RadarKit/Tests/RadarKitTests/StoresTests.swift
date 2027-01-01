import Testing
import Foundation
@testable import RadarKit

private func temp() -> URL { .temporaryDirectory.appending(path: "wr-\(UUID().uuidString)", directoryHint: .isDirectory) }

/// smooth-2: what counts as a visible change.
@Suite struct LooksSameTests {
    private func calm(_ age: Double, detail: Phrase = "Duvar sessiz", verdict: SensorReading.Verdict = .quiet) -> FusedReading {
        var r = FusedReading.none(at: 0)
        r.status = .calm; r.age = age
        r.sensors = [SensorReading(kind: .contact, verdict: verdict, age: age, detail: detail)]
        return r
    }

    @Test func agesCountInTheShownUnit() {
        #expect(calm(0.1) != calm(0.6) && calm(0.1).looksSame(as: calm(0.6)))
        #expect(!calm(1).looksSame(as: calm(3)))
        #expect(calm(130).looksSame(as: calm(170)) && !calm(130).looksSame(as: calm(190)))
        #expect(calm(0.1, verdict: .stale).looksSame(as: calm(1.1, verdict: .stale)))
        #expect(calm(0.1, verdict: .calibrating(0.421)).looksSame(as: calm(0.1, verdict: .calibrating(0.428))))
        #expect(!calm(0.1, verdict: .calibrating(0.421)).looksSame(as: calm(0.1, verdict: .calibrating(0.43))))
    }

    @Test func everythingElseCounts() {
        let a = calm(0)
        for change in [{ $0.status = .unsure }, { $0.roomIDs = [UUID()] }, { $0.agreeing = [.contact] }, { $0.explanation = "x" }, { $0.since = 1 },
                       { $0.seen = [NamedSubject(.cat, .camera)] }, { $0.canReachMotion = false }, { $0.simulated = true }, { $0.age = nil },
                       { $0.sensors = [] }, { $0.sensors[0].verdict = .motion }, { $0.sensors[0].detail = "3 darbe" }] as [(inout FusedReading) -> Void] {
            var b = a; change(&b)
            #expect(!a.looksSame(as: b))
        }
    }

    @Test func aQuietHourIsDrawnOnlyAFewTimes() {
        var f = FusionEngine(), shown: FusedReading?, raw = 0, drawn = 0, last: FusedReading?
        f.setState(.contact, .running)
        for t in stride(from: 0.0, to: 3600, by: 0.5) {
            f.ingest(Evidence(kind: .contact, time: t - 0.1 * abs(sin(t)), motion: 0.1, confidence: 0.9, detail: "Duvar sessiz"), at: t)
            let r = f.evaluate(at: t)
            if r != last { raw += 1; last = r }
            if shown.map({ !$0.looksSame(as: r) }) ?? true { drawn += 1; shown = r }
        }
        #expect(raw > 7000 && drawn <= 3, "raw \(raw), drawn \(drawn)")
    }
}

@MainActor @Suite struct PetJournalTests {
    private func seen(_ t: Double, _ s: Subject = .cat, conf: Double = 0.9, measured: Bool = true, room: UUID? = nil, demo: Bool = false) -> Evidence {
        Evidence(kind: .camera, time: t, motion: 0.5, confidence: conf, detail: "", roomID: room, subject: s, simulated: demo, motionMeasured: measured)
    }

    @Test func aSleepingCatIsOneMomentWithoutRedraws() {
        let j = PetJournal(url: nil), salon = UUID(); var redraws = 0
        let watch = j.objectWillChange.sink { redraws += 1 }; defer { watch.cancel() }
        for i in 0..<3600 { j.note(seen(Double(i) / 2, room: salon)) { _ in "Salon" } }
        #expect(j.moments.count == 1 && redraws == 1)
        let m = j.last(subject: .cat, source: .camera)
        #expect(m?.first == 0 && m?.last == 1799.5 && m?.count == 1 && m?.roomName == "Salon" && m?.title == "Kedi (kamera)")
    }

    @Test func repeatsWithinAMinuteAreGrouped() {
        let j = PetJournal(url: nil)
        for t in [0.0, 3, 50, 109, 200] { j.note(.dog, .sound, at: t, roomName: "Salon") }
        #expect(j.moments.map(\.count) == [1, 4] && j.moments.map(\.first) == [200, 0] && j.moments[1].last == 109)
        #expect(j.moments.allSatisfy { $0.roomName == nil })
        // A sensor that goes on sending the same bark for five seconds heard one bark.
        let k = PetJournal(url: nil)
        for t in stride(from: 0.0, to: 5, by: 0.2) + stride(from: 30.0, to: 35, by: 0.2) {
            k.note(Evidence(kind: .contact, time: t, motion: 0.1, confidence: 0.35, detail: "", roomID: UUID(), subject: .dog)) { _ in "Salon" }
        }
        #expect(k.moments.count == 1 && k.moments[0].count == 2 && k.moments[0].roomName == nil)
    }

    @Test func onlyPetsAndOnlyWhatNamedThem() {
        let j = PetJournal(url: nil)
        #expect(j.note(seen(0, .person)) == nil && j.note(.person, .sound, at: 0) == nil)
        #expect(j.note(seen(0, conf: 0.3)) == nil && j.note(seen(0, demo: true)) == nil)
        #expect(j.note(Evidence(kind: .radio, time: 0, motion: 1, confidence: 1, detail: "", subject: .cat)) == nil)
        #expect(j.note(Evidence(kind: .contact, time: 0, motion: 1, confidence: 1, detail: "")) == nil)
        // Seen, but nobody could say where.
        #expect(j.note(seen(0, conf: 0.4, measured: false)) != nil)
        let demo = PetJournal(url: temp().appending(path: "x"), isDemo: true)
        #expect(demo.note(seen(0, demo: true))?.simulated == true && demo.note(seen(0)) == nil)
        demo.save()
    }

    @Test func roomsAndSubjectsAreKeptApart() {
        let a = UUID(), b = UUID(), j = PetJournal(url: nil), name = { (id: UUID) in id == a ? "Salon" : "Mutfak" }
        j.note(seen(0, room: a), roomName: name); j.note(seen(5, room: b), roomName: name); j.note(seen(6, .dog, room: b), roomName: name)
        #expect(j.moments.map(\.roomName) == ["Mutfak", "Mutfak", "Salon"])
        #expect(j.last(subject: .cat)?.roomName == "Mutfak" && j.last(source: .sound) == nil && j.last()?.subject == .dog)
    }

    @Test func survivesRelaunchAndIsCapped() {
        let folder = temp(), url = folder.appending(path: "evcil.json"); defer { try? FileManager.default.removeItem(at: folder) }
        let j = PetJournal(url: url, cap: 3)
        for i in 0..<5 { j.note(.cat, .sound, at: Double(i) * 100) }
        j.note(.cat, .sound, at: 405); j.save()
        let next = PetJournal(url: url, cap: 3)
        #expect(next.moments == j.moments && next.moments.count == 3 && next.last()?.last == 405)
        // Continues the same moment after the relaunch.
        next.note(.cat, .sound, at: 430)
        #expect(next.moments.count == 3 && next.moments[0].count == 3)
        // An answer stays while the moment grows and over a relaunch.
        next.setLabel(.right, for: next.moments[0].id); next.note(.cat, .sound, at: 440); next.save()
        #expect(PetJournal(url: url, cap: 3).moments.map(\.label) == [.right, nil, nil])
        // The last answer to "when" is one that nobody called wrong.
        next.setLabel(.falseAlarm, for: next.moments[0].id)
        #expect(next.last()?.id == next.moments[1].id)
        next.note(.cat, .sound, at: 445)
        #expect(next.moments[0].count == 1 && next.moments[0].label == nil && next.last()?.last == 445)
        next.deleteAll()
        #expect(PetJournal(url: url).moments.isEmpty)
    }

    @Test func diaryMixesAndFilters() {
        let move = HomeEvent(start: 10, end: 20, sensors: [.contact], certain: true)
        let cat = HomeEvent(start: 30, end: 40, sensors: [.camera], subjects: [NamedSubject(.cat, .camera)], certain: true, duringGuard: true)
        let run = HomeEvent(start: 5, end: 50, sensors: [], certain: true, duringGuard: true, note: .guardRun(GuardRun(end: .user, blind: 0)))
        let gap = HomeEvent(start: 6, end: 9, sensors: [], certain: true, duringGuard: true, note: .gap)
        #expect((try? JSONDecoder().decode(HomeEvent.self, from: JSONEncoder().encode(gap))) == gap)
        #expect(DiaryEntry.list([gap], [], .guardMode).count == 1 && DiaryEntry.list([gap], [], .movement).isEmpty)
        let pet = PetMoment(subject: .dog, source: .sound, first: 25, last: 26)
        func ids(_ f: DiaryEntry.Filter) -> [UUID] { DiaryEntry.list([cat, move, run], [pet], f).map(\.id) }
        #expect(ids(.all) == [cat.id, pet.id, move.id, run.id] && ids(.pets) == [cat.id, pet.id])
        #expect(ids(.movement) == [cat.id, move.id] && ids(.guardMode) == [cat.id, run.id])
        #expect(AppLanguage.using(.english) { DiaryEntry.Filter.allCases.map(\.title) } == ["All", "Pets", "Movement", "Guard"])
    }
}

@MainActor @Suite struct WallCheckTests {
    private func check(_ place: String = "Salon", taps: Int = 3, heardTaps: Int = 3, felt: Int, heard: Int, falseFelt: Int = 0, falseHeard: Int = 0) -> WallCheck {
        WallCheck(place: place, tapsFelt: taps, tapsHeard: heardTaps, stepsFelt: felt, stepsHeard: heard, falseFelt: falseFelt, falseHeard: falseHeard, noise: 0.001, peak: 0.006)
    }

    @Test func theNewestCheckCountsAfterTheClockWasSetBack() {
        let s = WallCheckStore(url: nil)
        var good = check(felt: 20, heard: 20), deaf = check(taps: 0, heardTaps: 0, felt: 0, heard: 0)
        good.date = .now.addingTimeInterval(86400); deaf.date = .now
        s.add(good); s.add(deaf)
        #expect(s.latest?.id == deaf.id && s.forPlace("Salon")?.id == deaf.id)
    }

    @Test(arguments: [0, 1]) func aFileCutOffBetweenRowsIsNoticed(left: Int) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "duvar-\(UUID().uuidString)/w.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let s = WallCheckStore(url: url)
        s.add(check(felt: 20, heard: 20)); s.add(check(felt: 8, heard: 0))
        let lines = try Data(contentsOf: url).split(separator: UInt8(ascii: "\n"))
        try (left == 0 ? Data() : Data(lines[...1].joined(separator: Data("\n".utf8)))).write(to: url)
        let next = WallCheckStore(url: url)
        #expect(next.checks.count == left && next.problem != nil)
    }

    @Test func verdicts() {
        #expect(check(felt: 20, heard: 20).verdict == .good && check(taps: 2, felt: 16, heard: 0).verdict == .good)
        // Fewer than half of about thirty steps: the next walk would often read as "Sakin".
        #expect(check(felt: 8, heard: 0).verdict == .weak && check(felt: 15, heard: 20).verdict == .weak)
        #expect(check(felt: 5, heard: 20).verdict == .weak && check(felt: 0, heard: 0).verdict == .weak)
        #expect(check(taps: 1, felt: 0, heard: 12).verdict == .soundOnly && check(taps: 3, felt: 1, heard: 12).verdict == .soundOnly)
        #expect(check(taps: 0, heardTaps: 0, felt: 0, heard: 0).verdict == .deaf && check(taps: 0, heardTaps: 3, felt: 0, heard: 0).verdict == .soundOnly)
        #expect(check(taps: 1, heardTaps: 1, felt: 3, heard: 3).verdict == .deaf)
    }

    @Test func impulsesThatComeWithoutWalkingDoNotCount() {
        // The fridge shakes the wall just as often while everybody stands still.
        #expect(check(taps: 0, heardTaps: 0, felt: 20, heard: 20, falseFelt: 20, falseHeard: 20).verdict == .deaf)
        #expect(check(felt: 20, heard: 0, falseFelt: 12).verdict == .weak)
        #expect(check(felt: 20, heard: 0, falseFelt: 2).verdict == .good)
        // Steps "felt" where no knock was: something else shook the phone.
        #expect(check(taps: 0, felt: 20, heard: 0).verdict == .weak)
        // Different lengths are compared per second.
        #expect(WallCheck.judge(tapsAsked: 3, tapsFelt: 3, tapsHeard: 0, stepsFelt: 20, stepsHeard: 0, falseFelt: 5, falseHeard: 0, walkSeconds: 40, stillSeconds: 10) == .weak)
        #expect(!check(felt: 5, heard: 20).isPassed && check(felt: 20, heard: 0).isPassed)
    }

    @Test func storeKeepsTheLastOnesByPlace() {
        let folder = temp(), url = folder.appending(path: "d.json"); defer { try? FileManager.default.removeItem(at: folder) }
        let s = WallCheckStore(url: url, cap: 3)
        #expect(s.latest == nil)
        for (i, p) in ["Yatak odası", "Salon", " yatak odasi ", "Mutfak"].enumerated() {
            var c = check(p, felt: i * 6, heard: 0); c.date = Date(timeIntervalSinceReferenceDate: Double(i)); s.add(c)
        }
        var demo = check(felt: 20, heard: 0); demo.simulated = true; s.add(demo)
        let next = WallCheckStore(url: url, cap: 3)
        #expect(next.checks == s.checks && next.places == ["Mutfak", "yatak odasi", "Salon"])
        #expect(next.latest?.place == "Mutfak" && next.forPlace("YATAK ODASI")?.stepsFelt == 12 && next.forPlace("Banyo") == nil)
        next.delete(next.latest!.id)
        #expect(WallCheckStore(url: url).checks.count == 2)
        next.deleteAll()
        #expect(WallCheckStore(url: url).checks.isEmpty)
    }

    @Test func everyVerdictHasBothLanguages() {
        for v in WallCheck.Verdict.allCases {
            for say in [{ v.title }, { v.meaning }] {
                let p = Phrase(say)
                #expect(!p.turkish.isEmpty && !p.english.isEmpty && p.turkish != p.english)
            }
        }
    }
}

@MainActor @Suite struct TrialRecorderTests {
    private func make(cap: Int = TrialRecorder.cap, on: Bool = true) -> (TrialRecorder, URL, UserDefaults) {
        let folder = temp(), d = TestDefaults()
        let r = TrialRecorder(folder: folder, cap: cap, defaults: d)
        if on { r.isOn = true }
        return (r, folder, d)
    }
    private func row(_ t: Double, demo: Bool = false) -> TrialRow {
        TrialRow(time: t, kind: .contact, motion: 0.123456789, confidence: 0.8, vibrationPeak: 0.00123456, vibrationRMS: 0.0004, bands: [-61.23456, -.infinity],
                 felt: true, rate: 99.87654, handled: false, simulated: demo)
    }
    private func files(_ folder: URL) -> [Trial] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).compactMap { try? JSONDecoder().decode(Trial.self, from: Data(contentsOf: $0)) }
    }

    @Test func offByDefaultAndTheChoiceIsKept() {
        let (r, folder, d) = make(on: false); defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!r.isOn)
        r.record(row(1)); r.save(.missed, at: 2); r.save()
        #expect(files(folder).isEmpty)
        r.isOn = true
        #expect(TrialRecorder(folder: folder, defaults: d).isOn)
    }

    @Test func aMissIsTheLastMinute() async throws {
        let (r, folder, _) = make(); defer { try? FileManager.default.removeItem(at: folder) }
        for i in 0..<3000 { r.record(row(1000 + Double(i) / 10)) }
        r.status = .calm; r.record(row(1300))
        r.save(.missed, who: .pet, at: 1300); r.save()
        let t = try #require(files(folder).first)
        #expect(t.label == .missed && t.who == .pet && abs(t.start - 1240.1) < 0.01 && t.rows.count == 600)
        #expect(t.rows[0].time == 0 && t.rows.last?.time == 59.9 && t.rows.last?.status == .calm)
        #expect(t.rows[0].motion == 0.1235 && t.rows[0].vibrationPeak == 0.001235 && t.rows[0].bands == [-61.23, -999] && t.rows[0].rate == 99.88)
        for _ in 0..<100 where r.count != 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(r.count == 1 && r.size > 10_000 && r.problem == nil)
    }

    @Test func aRowOfTheLogCanBeLabelledLater() throws {
        let (r, folder, _) = make(); defer { try? FileManager.default.removeItem(at: folder) }
        let e = HomeEvent(start: 100, end: 110, sensors: [.contact], roomName: "Ayşe'nin odası", certain: true)
        for i in 0..<6000 {
            let t = Double(i) / 10
            if (100..<111).contains(t) { r.remember(e) }
            r.record(row(t))
        }
        r.save(.falseAlarm, who: .appliance, about: e); r.save(.right, who: .person, about: e)
        let lost = HomeEvent(start: 5, end: 6, sensors: [], certain: false)
        r.save(.unsure, about: lost); r.save()
        let all = files(folder)
        #expect(all.count == 2)
        let t = try #require(all.first { $0.id == e.id })
        #expect(t.label == .right && t.who == .person && t.start == 70 && t.eventStart == 30 && t.eventEnd == 40 && t.rows.count == 601)
        #expect(all.first { $0.id == lost.id }?.rows.isEmpty == true)
        let text = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        #expect(!text.contains("Ayşe"))
    }

    @Test func aWholeWallCheckIsKept() throws {
        let (r, folder, _) = make(); defer { try? FileManager.default.removeItem(at: folder) }
        for i in 0..<4000 { if i == 500 { r.beginCheck(at: 50) }; r.record(row(Double(i) / 10)) }
        let c = WallCheck(place: "Ayşe'nin odası", tapsFelt: 3, tapsHeard: 3, stepsFelt: 20, stepsHeard: 3, falseFelt: 0, falseHeard: 0, noise: 0.001, peak: 0.01)
        r.finishCheck(c); r.finishCheck(c); r.save()
        let t = try #require(files(folder).first)
        #expect(t.rows.count == 3500 && t.check?.verdict == .good && t.check?.place == "" && t.label == nil)
    }

    @Test func demoIsRefused() {
        let (r, folder, _) = make(); defer { try? FileManager.default.removeItem(at: folder) }
        r.record(row(1, demo: true)); r.record(Evidence(kind: .radio, time: 1, motion: 1, confidence: 1, detail: "", simulated: true))
        r.save(.missed, at: 2); r.save()
        #expect(files(folder).allSatisfy { $0.rows.isEmpty })
        r.deleteAll(); r.isDemo = true
        r.record(row(3)); r.beginCheck(at: 3); r.save(.right, at: 4); r.save(.right, about: HomeEvent(start: 3, end: 4, sensors: [], certain: true)); r.save()
        #expect(files(folder).isEmpty)
    }

    @Test func theOldestFilesMakeRoom() throws {
        let (r, folder, _) = make(cap: 200_000); defer { try? FileManager.default.removeItem(at: folder) }
        for i in 0..<600 { r.record(row(Double(i) / 10)) }
        for i in 0..<8 { r.save(i == 7 ? .right : .missed, at: 59); r.save(); Thread.sleep(forTimeInterval: 0.01) }
        let size = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]).reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        #expect(size <= 200_000 && size > 100_000 && files(folder).contains { $0.label == .right })
    }

    @Test func aDamagedFileDoesNotSpoilTheExport() async throws {
        let (r, folder, _) = make(); defer { for f in [folder.path, folder.path + "-export"] { try? FileManager.default.removeItem(atPath: f) } }
        r.record(row(1)); r.save(.missed, at: 2); r.save()
        try Data("{\"version\":1,\"rows\":[{\"t\":".utf8).write(to: folder.appending(path: "x.json"))
        let url = try #require(await r.export())
        #expect(try JSONDecoder().decode([Trial].self, from: Data(contentsOf: url)).count == 1)
    }

    @Test func exportIsOneFileAndDeleteLeavesNothing() async throws {
        let (r, folder, _) = make(); defer { for f in [folder.path, folder.path + "-export"] { try? FileManager.default.removeItem(atPath: f) } }
        #expect(await r.export() == nil)
        for i in 0..<600 { r.record(row(Double(i) / 10)) }
        r.save(.missed, at: 59); r.save(.right, at: 59)
        let url = try #require(await r.export())
        #expect(try JSONDecoder().decode([Trial].self, from: Data(contentsOf: url)).count == 2)
        r.deleteAll(); r.save()
        #expect(files(folder).isEmpty && !FileManager.default.fileExists(atPath: url.path))
        r.save(.missed, at: 59); r.save()
        #expect(files(folder).first?.rows.isEmpty == true)
    }
}
private func + (a: StrideTo<Double>, b: StrideTo<Double>) -> [Double] { Array(a) + Array(b) }
