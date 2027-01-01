import Foundation
import Combine

/// What the user says about a row of the log, or that a row is missing.
public enum TrialLabel: String, Codable, Sendable, CaseIterable, Identifiable {
    case right, falseAlarm, missed, unsure
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .right: L("Doğru", "Right")
        case .falseAlarm: L("Yanlış alarm", "False alarm")
        case .missed: L("Kaçırdı", "Missed")
        case .unsure: L("Emin değilim", "Not sure")
        }
    }
}

/// Who or what it really was, as far as the user knows.
public enum TrialSubject: String, Codable, Sendable, CaseIterable, Identifiable {
    case pet, person, appliance, unknown
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .pet: L("Evcil hayvan", "Pet")
        case .person: L("İnsan", "Person")
        case .appliance: L("Ev aleti", "Appliance")
        case .unknown: L("Bilmiyorum", "I don’t know")
        }
    }
}

/// One line of measured numbers from one sensor. No text, no names, nothing that sound or a picture could be made of.
public struct TrialRow: Codable, Sendable, Equatable {
    /// Calendar time, seconds since reference date. In a file: seconds since its `start`.
    public var time: TimeInterval
    public var kind: SensorKind
    public var motion: Double?
    public var confidence: Double?
    /// g, over the stretch since the row before.
    public var vibrationPeak: Double?
    public var vibrationRMS: Double?
    /// Vibration energy in a few fixed bands, lowest first, in dB. Too coarse for speech; never from the microphone in more
    /// than one value.
    public var bands: [Double]?
    /// Loudness of the thump band of the microphone, dBFS.
    public var soundLevel: Double?
    public var felt: Bool?
    public var heard: Bool?
    /// Delivery rate of the sensor, Hz.
    public var rate: Double?
    public var handled: Bool?
    /// What the app was saying at that moment.
    public var status: HomeStatus?
    /// Never in a file: such a row is refused.
    public var simulated = false

    enum CodingKeys: String, CodingKey {
        case time = "t", kind = "k", motion = "m", confidence = "c", vibrationPeak = "vp", vibrationRMS = "vr", bands = "b",
             soundLevel = "sl", felt = "f", heard = "h", rate = "hz", handled = "x", status = "s"
    }

    public init(time: TimeInterval, kind: SensorKind, motion: Double? = nil, confidence: Double? = nil, vibrationPeak: Double? = nil,
                vibrationRMS: Double? = nil, bands: [Double]? = nil, soundLevel: Double? = nil, felt: Bool? = nil, heard: Bool? = nil,
                rate: Double? = nil, handled: Bool? = nil, status: HomeStatus? = nil, simulated: Bool = false) {
        self.time = time; self.kind = kind; self.motion = motion; self.confidence = confidence
        self.vibrationPeak = vibrationPeak; self.vibrationRMS = vibrationRMS; self.bands = bands; self.soundLevel = soundLevel
        self.felt = felt; self.heard = heard; self.rate = rate; self.handled = handled; self.status = status; self.simulated = simulated
    }

    /// Four significant digits are more than any of these sensors has. JSON has no word for infinity.
    func forFile(start: TimeInterval) -> TrialRow {
        func short(_ v: Double?) -> Double? {
            guard let v, v.isFinite else { return nil }
            guard v != 0 else { return 0 }
            let scale = pow(10, 3 - log10(abs(v)).rounded(.down))
            return scale.isFinite ? (v * scale).rounded() / scale : v
        }
        var r = self
        r.time = ((time - start) * 1000).rounded() / 1000
        r.motion = short(motion); r.confidence = short(confidence); r.vibrationPeak = short(vibrationPeak); r.vibrationRMS = short(vibrationRMS)
        r.bands = bands?.map { short($0) ?? -999 }; r.soundLevel = short(soundLevel); r.rate = short(rate)
        return r
    }
}

/// One file of test data.
public struct Trial: Codable, Sendable, Equatable {
    public var version = 1
    public var id: UUID
    /// Calendar time of the first row.
    public var start: TimeInterval
    public var label: TrialLabel?
    public var who: TrialSubject?
    /// The labelled event, on the clock of the rows. No place in it.
    public var eventStart: TimeInterval?
    public var eventEnd: TimeInterval?
    public var wasCertain: Bool?
    /// Without the user's name for the place.
    public var check: WallCheck?
    public var rows: [TrialRow]
}

/// Test data for tuning, only when the user switched it on, only numbers, only on this phone until the user shares it.
/// Keeps the last minute in memory and writes a file when something gets a label or a wall check ends.
@MainActor public final class TrialRecorder: ObservableObject {
    public nonisolated static let window: TimeInterval = 60
    /// Bytes on disk; the oldest files make room.
    public nonisolated static let cap = 50_000_000

    /// Off by default. Switching off forgets what is in memory; files stay until the user deletes them.
    @Published public var isOn: Bool {
        didSet {
            guard isOn != oldValue else { return }
            defaults.set(isOn, forKey: Self.key)
            if !isOn { forget() }
        }
    }
    /// Set by the shell with demo mode: then nothing is taken and nothing is saved, whatever it claims to be.
    public var isDemo = false { didSet { if isDemo != oldValue { forget() } } }
    @Published public private(set) var count = 0
    /// Bytes on disk.
    @Published public private(set) var size = 0
    @Published public private(set) var problem: Phrase?
    /// What the app says now; stamped on rows that bring none.
    public var status: HomeStatus?

    private static let key = "trialRecorder"
    private let defaults: UserDefaults
    private let files: TrialFiles
    private var rows: [TrialRow] = []
    /// Recent events, so that a row of the log can still be labelled minutes later. In memory only.
    private var clips: [Clip] = []
    private struct Clip { var id: UUID; var start: TimeInterval; var rows: [TrialRow]? }
    private static let clipCap = 30
    /// A whole wall check may be longer than the window, but not endless.
    private static let checkLimit: TimeInterval = 900
    private var checkStart: TimeInterval?

    public init(folder: URL = TrialRecorder.defaultFolder, cap: Int = TrialRecorder.cap, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isOn = defaults.bool(forKey: Self.key)
        files = TrialFiles(folder: folder, cap: cap)
        files.look(done: found)
    }
    public nonisolated static var defaultFolder: URL { .applicationSupportDirectory.appending(path: "trials", directoryHint: .isDirectory) }

    // MARK: Rows

    /// About 10 rows a second per sensor at most.
    public func record(_ row: TrialRow) {
        guard isOn, !isDemo, !row.simulated, row.time.isFinite else { return }
        var row = row
        row.status = row.status ?? status
        if let last = rows.last, row.time < last.time - 5 { rows.removeAll() } // the clock was set back
        rows.append(row)
        for i in clips.indices where clips[i].rows == nil && row.time >= clips[i].start + Self.window / 2 { clips[i].rows = around(clips[i].start) }
        trim(row.time)
    }

    /// For sensors with nothing more to tell than their evidence.
    public func record(_ e: Evidence) {
        record(TrialRow(time: e.time, kind: e.kind, motion: e.motionMeasured ? e.motion : nil, confidence: e.confidence, simulated: e.simulated))
    }

    /// Call with every new or growing event of the log. Its half minute before and after stays in memory for a later label.
    public func remember(_ event: HomeEvent) {
        guard isOn, !isDemo, event.note == nil, !clips.contains(where: { $0.id == event.id }) else { return }
        clips.append(Clip(id: event.id, start: event.start))
        if clips.count > Self.clipCap { clips.removeFirst() }
    }

    // MARK: Saving

    /// The user's word about an event. Saves the numbers around it, or the word alone when they are no longer in memory.
    /// A second label for the same event replaces the first.
    public func save(_ label: TrialLabel, who: TrialSubject? = nil, about event: HomeEvent) {
        guard isOn, !isDemo else { return }
        let rows = clips.first { $0.id == event.id }.map { $0.rows ?? around($0.start) } ?? around(event.start)
        write(Trial(id: event.id, start: 0, label: label, who: who, eventStart: event.start, eventEnd: event.end, wasCertain: event.certain, rows: rows),
              fallback: event.start)
    }

    /// "Bir şeyi kaçırdı", or any word about right now: saves the last minute.
    public func save(_ label: TrialLabel, who: TrialSubject? = nil, at now: TimeInterval) {
        guard isOn, !isDemo else { return }
        write(Trial(id: UUID(), start: 0, label: label, who: who, rows: rows.filter { $0.time > now - Self.window }), fallback: now)
    }

    /// From here on every row is kept, up to `finishCheck` or `cancelCheck`.
    public func beginCheck(at now: TimeInterval) {
        guard isOn, !isDemo else { return }
        checkStart = now
    }
    public func finishCheck(_ check: WallCheck) {
        guard let start = checkStart else { return }
        checkStart = nil
        guard isOn, !isDemo, !check.simulated else { return }
        var check = check
        check.place = ""
        write(Trial(id: check.id, start: 0, check: check, rows: rows.filter { $0.time >= start }), fallback: start)
    }
    public func cancelCheck() { checkStart = nil }

    // MARK: Files

    /// One JSON file with all trials, for the share sheet. nil when there is nothing or no space; then `problem` says why.
    public func export() async -> URL? {
        let result = await files.export()
        if case .failure(let error) = result { problem = Self.text(error) }
        return try? result.get()
    }

    /// Also deletes what is in memory and an exported copy.
    public func deleteAll() {
        forget()
        files.deleteAll(done: found)
    }

    /// Returns when everything handed over is on disk.
    public func save() { files.wait() }

    private func forget() { rows = []; clips = []; checkStart = nil }
    private func around(_ t: TimeInterval) -> [TrialRow] { rows.filter { abs($0.time - t) <= Self.window / 2 } }

    private func trim(_ now: TimeInterval) {
        if let start = checkStart, now - start > Self.checkLimit { checkStart = nil }
        let oldest = min(now - Self.window, checkStart ?? .infinity)
        // In portions: removing the front of an array moves all the rest.
        guard let first = rows.first, first.time < oldest - Self.window / 4 else { return }
        rows.removeAll { $0.time < oldest }
    }

    private func write(_ trial: Trial, fallback: TimeInterval) {
        var t = trial
        t.start = t.rows.map(\.time).min() ?? fallback
        t.eventStart = t.eventStart.map { $0 - t.start }; t.eventEnd = t.eventEnd.map { $0 - t.start }
        let start = t.start
        files.write(t, start: start, done: found)
    }

    private nonisolated var found: @Sendable (TrialFiles.State) -> Void {
        { [weak self] s in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated {
                guard let self else { return }
                if self.count != s.count { self.count = s.count }
                if self.size != s.size { self.size = s.size }
                let p = s.error.map(Self.text)
                if self.problem != p { self.problem = p }
            } }
        }
    }
    private static func text(_ error: Error) -> Phrase {
        Storage.isFull(error) ? Phrase("Telefonda yer yok. Test verisi kaydedilemiyor, yer aç.", "The phone is full. Test data cannot be saved. Free up some space.")
            : Phrase("Test verisi kaydedilemedi.", "Test data could not be saved.")
    }
}

/// The folder with one JSON file per trial. All work on one background queue.
private final class TrialFiles: @unchecked Sendable {
    struct State: Sendable { var count: Int; var size: Int; var error: (any Error)? }

    private let folder: URL
    private let cap: Int
    private let queue = DispatchQueue(label: "duvar.trials", qos: .utility)
    /// Beside the folder, not in it. As large as all trials together, so it does not outlive the next launch.
    private var exported: URL {
        folder.deletingLastPathComponent().appending(path: folder.lastPathComponent + "-export/duvar-test-verisi.json")
    }
    init(folder: URL, cap: Int) { self.folder = folder; self.cap = cap }

    func look(done: @escaping @Sendable (State) -> Void) {
        queue.async { try? FileManager.default.removeItem(at: self.exported); done(self.state()) }
    }
    func wait() { queue.sync {} }

    func write(_ trial: Trial, start: TimeInterval, done: @escaping @Sendable (State) -> Void) {
        queue.async {
            do {
                var trial = trial
                trial.rows = trial.rows.map { $0.forFile(start: start) }
                try Storage.write(JSONEncoder().encode(trial), to: self.folder.appending(path: trial.id.uuidString + ".json"))
                self.makeRoom()
                done(self.state())
            } catch { done(self.state(error)) }
        }
    }

    func export() async -> Result<URL?, any Error> {
        await withCheckedContinuation { reply in
            queue.async {
                // Copied as they are, so one damaged file would make all of the export unreadable.
                let list = self.list().filter { f in
                    (try? Data(contentsOf: f.url)).map { (try? JSONSerialization.jsonObject(with: $0)) is [String: Any] } ?? false
                }
                guard !list.isEmpty else { return reply.resume(returning: .success(nil)) }
                reply.resume(returning: Result {
                    // Piece by piece, so that 50 MB never sit in memory.
                    try Storage.write(Data("[\n".utf8), to: self.exported)
                    let out = try FileHandle(forWritingTo: self.exported)
                    defer { try? out.close() }
                    try out.seekToEnd()
                    for (i, f) in list.enumerated() {
                        if i > 0 { try out.write(contentsOf: Data(",\n".utf8)) }
                        try out.write(contentsOf: Data(contentsOf: f.url))
                    }
                    try out.write(contentsOf: Data("\n]\n".utf8))
                    return self.exported
                })
            }
        }
    }

    func deleteAll(done: @escaping @Sendable (State) -> Void) {
        queue.async {
            var failure: (any Error)?
            for url in self.list().map(\.url) + [self.exported] where FileManager.default.fileExists(atPath: url.path) {
                do { try FileManager.default.removeItem(at: url) } catch { failure = error }
            }
            done(self.state(failure))
        }
    }

    /// Oldest first.
    private func list() -> [(url: URL, size: Int, date: Date)] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        return all.filter { $0.pathExtension == "json" }.map { url in
            let v = try? url.resourceValues(forKeys: keys)
            return (url, v?.fileSize ?? 0, v?.contentModificationDate ?? .distantPast)
        }.sorted { ($0.date, $0.url.path) < ($1.date, $1.url.path) }
    }
    private func makeRoom() {
        let all = list()
        var size = all.reduce(0) { $0 + $1.size }
        for f in all.dropLast() where size > cap {
            if (try? FileManager.default.removeItem(at: f.url)) != nil { size -= f.size }
        }
    }
    private func state(_ error: (any Error)? = nil) -> State {
        let all = list()
        return State(count: all.count, size: all.reduce(0) { $0 + $1.size }, error: error)
    }
}
