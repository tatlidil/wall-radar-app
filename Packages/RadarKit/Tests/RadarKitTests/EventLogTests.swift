import Testing
import Foundation
@testable import RadarKit

private func reading(_ s: HomeStatus, _ t: Double, hint: Bool = false, kinds: [SensorKind] = [.contact], rooms: [UUID] = []) -> FusedReading {
    FusedReading(status: s, roomIDs: rooms, agreeing: s == .motion || hint ? kinds : [], sensors: [], age: 0, since: t,
                 hintsMotion: hint, simulated: false, explanation: "")
}
private func ev(_ k: SensorKind, _ s: Subject?, _ t: Double, conf: Double = 0.8) -> Evidence {
    Evidence(kind: k, time: t, motion: 0.8, confidence: conf, detail: "", subject: s)
}

@Suite struct EventGrouperTests {
    @Test func burstsBecomeOneEvent() {
        var g = EventGrouper(), closed: [HomeEvent] = []
        for i in 0..<1200 {
            let t = Double(i) / 10
            let moving = (10..<14).contains(t) || (25..<30).contains(t) || (80..<82).contains(t)
            let out = g.update(reading(moving ? .motion : .calm, t), at: t)
            if out != nil, g.current == nil { closed.append(out!) }
        }
        #expect(closed.count == 2)
        #expect(abs(closed[0].start - 10) < 0.2 && abs(closed[0].duration - 20) < 0.3)
        #expect(abs(closed[1].duration - 2) < 0.3)
    }

    @Test func calmAndBlindTimeMakeNoEvents() {
        var g = EventGrouper()
        for i in 0..<600 {
            let s: HomeStatus = [.calm, .noReading, .unsure][i / 200]
            #expect(g.update(reading(s, Double(i)), at: Double(i)) == nil)
        }
        #expect(g.finish() == nil)
    }

    @Test func shortHintIsDroppedLongHintIsUncertain() {
        var g = EventGrouper()
        for i in 0..<30 { #expect(g.update(reading(.unsure, 0, hint: true), at: Double(i) / 10) == nil) }
        #expect(g.update(reading(.calm, 3), at: 3) == nil)
        for i in 0..<60 { _ = g.update(reading(.unsure, 4, hint: true), at: 4 + Double(i) / 10) }
        #expect(g.current?.certain == false && g.current?.start == 4)
        _ = g.update(reading(.motion, 11), at: 11)
        #expect(g.current?.certain == true)
    }

    @Test func onlyCameraOrAnimalSoundMayNameSomeone() {
        #expect(NamedSubject(ev(.camera, .person, 0)) == NamedSubject(.person, .camera))
        #expect(NamedSubject(ev(.contact, .dog, 0)) == NamedSubject(.dog, .sound))
        #expect(NamedSubject(ev(.contact, .person, 0)) == nil)
        #expect(NamedSubject(ev(.radio, .cat, 0)) == nil)
        #expect(NamedSubject(ev(.sonar, .person, 0)) == nil)
        #expect(NamedSubject(ev(.camera, .cat, 0, conf: 0.3)) == nil)
        #expect(NamedSubject(ev(.camera, nil, 0)) == nil)
    }

    @Test func subjectNearTheEventIsKeptOldOneIsNot() {
        var g = EventGrouper()
        g.note(ev(.camera, .person, 0)); g.note(ev(.contact, .cat, 50))
        _ = g.update(reading(.motion, 55), at: 55)
        #expect(g.current?.subjects == [NamedSubject(.cat, .sound)])
        g.note(ev(.camera, .dog, 56)); g.note(ev(.radio, .person, 56))
        #expect(g.current?.subjects.count == 2)
    }

    @Test func roomSensorsAndGuardAreRecorded() {
        let a = UUID(), b = UUID(); var g = EventGrouper()
        _ = g.update(reading(.motion, 0), at: 0)
        _ = g.update(reading(.motion, 0, kinds: [.contact, .radio], rooms: [a]), at: 1, guarding: true) { _ in "Salon" }
        _ = g.update(reading(.motion, 0, kinds: [.radio], rooms: [b]), at: 2) { _ in "Mutfak" }
        let e = g.finish()
        #expect(e?.sensors == [.contact, .radio] && e?.roomID == a && e?.roomName == "Salon" && e?.duringGuard == true)
    }
}

@MainActor @Suite struct EventLogTests {
    private func temp() -> URL { .temporaryDirectory.appending(path: "wr-\(UUID().uuidString)/gunluk.json") }
    private func setAside(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).filter { $0.hasSuffix(".bozuk") }
    }
    private func event(_ t: Double) -> HomeEvent { HomeEvent(start: t, end: t + 1, sensors: [.contact], certain: true) }

    @Test func survivesRelaunchAndCaps() {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = EventLog(url: url, cap: 5)
        for i in 0..<9 { log.upsert(event(Double(i)), now: Double(i)) }
        #expect(log.events.map(\.start) == [8, 7, 6, 5, 4])
        log.save()
        #expect(EventLog(url: url, cap: 5).events == log.events)
    }

    @Test func growingEventIsUpdatedInPlace() {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = EventLog(url: url); var e = event(0)
        log.upsert(e, now: 0)
        e.end = 5; log.upsert(e, now: 5); log.settle()
        #expect(log.events.count == 1 && EventLog(url: url).events.first?.end == 1)
        e.end = 12; log.upsert(e, now: 12); log.settle()
        #expect(EventLog(url: url).events.first?.end == 12)
        e.end = 13; log.upsert(e, now: 13); log.save()
        #expect(EventLog(url: url).events.first?.end == 13)
    }

    /// iOS closed the app right after an event had become certain; the log went on saying "belki".
    @Test func theLastChangeOfAnEventIsWrittenWithoutAnotherOne() async throws {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = EventLog(url: url); var e = event(0); e.certain = false
        log.upsert(e, now: 0, interval: 0.2)
        e.certain = true; e.end = 5; log.upsert(e, now: 0.1, interval: 0.2); log.settle()
        #expect(EventLog(url: url).events.first?.certain == false)
        for _ in 0..<100 where EventLog(url: url).events.first?.certain != true { try await Task.sleep(for: .milliseconds(20)) }
        #expect(EventLog(url: url).events.first == e)
    }

    @Test func deleteAllRemovesTheFile() {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = EventLog(url: url); log.upsert(event(0), now: 0); log.settle()
        #expect(FileManager.default.fileExists(atPath: url.path))
        log.deleteAll()
        #expect(log.events.isEmpty && !FileManager.default.fileExists(atPath: url.path))
        #expect(EventLog(url: url).events.isEmpty)
    }

    @Test func damagedFileIsSetAsideNotOverwritten() throws {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{oops".utf8).write(to: url)
        let log = EventLog(url: url)
        #expect(log.events.isEmpty && log.problem != nil)
        #expect(setAside(url).count == 1)
    }

    // MARK: recovery-10

    @Test func oneUnknownRowDoesNotTakeTheOthersWithIt() throws {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let old = EventLog(url: url)
        for i in 0..<300 { old.upsert(event(Double(i)), now: Double(i)) }
        old.save()
        var text = try String(contentsOf: url, encoding: .utf8)
        text.replace("contact", with: "seismograph", maxReplacements: 1)
        // As version 0.1 wrote it, all on one line.
        try Data(text.replacing("\n", with: "").utf8).write(to: url)
        let log = EventLog(url: url)
        #expect(log.events.count == 299 && setAside(url).count == 1)
        #expect(log.problem == Phrase("Günlük: okunamayan 1 satır atlandı. Eski dosya saklandı.",
                                      "The log: 1 row could not be read and was skipped. The old file was kept."))
        // The warning survives new events and a relaunch, and goes only when the user has seen it.
        log.upsert(event(400), now: 400); log.save()
        #expect(log.problem != nil && log.canDismissProblem)
        let next = EventLog(url: url)
        #expect(next.events.count == 300 && next.problem == log.problem && setAside(url).count == 1)
        next.dismissReadProblem()
        #expect(next.problem == nil && EventLog(url: url).problem == nil)
    }

    @Test func damagedAndCutOffFileKeepsItsWholeRows() throws {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let old = EventLog(url: url)
        for i in 0..<20 { old.upsert(event(Double(i)), now: Double(i)) }
        old.save()
        var data = try Data(contentsOf: url)
        data.removeLast(40)
        try data.write(to: url)
        let log = EventLog(url: url); log.settle()
        #expect(log.events.map(\.start) == (1..<20).reversed().map(Double.init))
    }

    @Test func aSecondDamagedFileDoesNotReplaceTheFirst() throws {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        for i in 1...3 {
            try Data("{oops \(i)".utf8).write(to: url)
            _ = EventLog(url: url)
            #expect(setAside(url).count == i)
        }
        EventLog(url: url).deleteAll()
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).isEmpty)
    }

    // MARK: recovery-11

    /// A folder that cannot be written stands in for the full disk; see also `outOfSpaceIsNamed`.
    @Test func failedWriteIsShownAndTriedAgainByItself() async throws {
        let url = temp(), folder = url.deletingLastPathComponent(); defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the folder should be.
        try Data("x".utf8).write(to: folder)
        let log = EventLog(url: url, retry: 0.05)
        #expect(await log.checkCanSave() == Phrase("Günlük kaydedilemedi.", "The log could not be saved."))
        log.upsert(event(1), now: 1); log.save()
        #expect(log.problem != nil && !log.canDismissProblem)
        try FileManager.default.removeItem(at: folder)
        for _ in 0..<100 where log.problem != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(log.problem == nil && EventLog(url: url).events.count == 1)
        #expect(await log.checkCanSave() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["gunluk.json"])
    }

    @Test func outOfSpaceIsNamed() {
        #expect(Storage.isFull(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)))
        #expect(Storage.isFull(NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])))
        #expect(!Storage.isFull(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
    }

    /// Needs a small full disk: WR_FULL_DISK=/Volumes/x, made with `hdiutil create -size 8m -fs HFS+`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WR_FULL_DISK"] != nil))
    func realFullDisk() async throws {
        let disk = URL(filePath: ProcessInfo.processInfo.environment["WR_FULL_DISK"]!), filler = disk.appending(path: "filler")
        let log = EventLog(url: disk.appending(path: "gunluk.json"), retry: 0.05)
        log.upsert(event(1), now: 1); log.save()
        #expect(log.problem == nil)
        FileManager.default.createFile(atPath: filler.path, contents: nil)
        let h = try FileHandle(forWritingTo: filler)
        for n in [1 << 20, 1 << 12, 1] { while (try? h.write(contentsOf: Data(count: n))) != nil {} }
        try? h.close()
        for i in 2..<60 { log.upsert(event(Double(i)), now: Double(i)) }
        log.save()
        let full = Phrase("Telefonda yer yok. Günlük kaydedilemiyor, yer aç.", "The phone is full. The log cannot be saved. Free up some space.")
        #expect(log.problem == full)
        #expect(await log.checkCanSave() == full)
        #expect(EventLog(url: disk.appending(path: "gunluk.json")).events.count == 1)
        try FileManager.default.removeItem(at: filler)
        for _ in 0..<100 where log.problem != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(log.problem == nil && EventLog(url: disk.appending(path: "gunluk.json")).events.count == 59)
    }

    // MARK: smooth-7

    @Test func addingToAFullLogDoesNotWriteOnTheCallersThread() {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = EventLog(url: url)
        for i in 0..<500 { log.upsert(event(Double(i)), now: Double(i), interval: 0) }
        log.save()
        let clock = ContinuousClock(), costs = (500..<540).map { i in
            let c = clock.measure { log.upsert(event(Double(i)), now: Double(i)) }
            log.settle()
            return c
        }.sorted()
        #expect(costs[20] < .milliseconds(1), "median \(costs[20]), slowest \(costs[39])")
        #expect(EventLog(url: url).events == log.events)
    }

    @Test func clockSetBackDoesNotHoldUpTheLog() {
        let url = temp(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = EventLog(url: url); var e = event(5000)
        log.upsert(e, now: 5000)
        e.subjects = [NamedSubject(.cat, .sound)]; log.upsert(e, now: 1400); log.settle()
        #expect(EventLog(url: url).events == [e])
        var g = EventGrouper()
        _ = g.update(reading(.motion, 5000), at: 5000); _ = g.update(reading(.motion, 5000), at: 5010)
        let closed = g.update(reading(.motion, 1400), at: 1400)
        #expect(closed?.end == 5010 && g.current == nil)
        _ = g.update(reading(.motion, 1400), at: 1400.5); _ = g.update(reading(.motion, 1400), at: 1410)
        #expect(g.current?.start == 1400 && g.current?.duration == 10)
    }

    @Test func theUsersWordStaysWhileTheEventGrows() {
        let log = EventLog(url: nil); var e = event(0)
        log.upsert(e, now: 0); log.setLabel(.falseAlarm, for: e.id)
        e.end = 9; log.upsert(e, now: 9)
        #expect(log.events[0].label == .falseAlarm && log.events[0].end == 9)
        log.setLabel(nil, for: e.id)
        #expect(log.events[0].label == nil)
    }
}
