import Foundation

/// Rows in a small JSON file: read once at launch, written on a background queue, never lost silently.
/// The owner keeps the rows; this keeps them on disk.
@MainActor final class RowStore<Row: Codable & Sendable> {
    /// Called with the problem to show whenever that changes.
    var changed: (Phrase?) -> Void = { _ in }
    var problem: Phrase? { writeProblem ?? readProblem }
    var canDismissProblem: Bool { writeProblem == nil && readProblem != nil }

    private let file: RowFile<Row>?
    private let name: Phrase
    private let retry: TimeInterval
    private var writeProblem: Phrase?
    private var readProblem: Phrase?
    private var rows: [Row] = []
    /// Counts the changes; `onDisk` is the last one known to be written, `reported` the last one with a result.
    private var change = 0, onDisk = 0, reported = 0
    private var lastWrite: TimeInterval = -.infinity
    private var isRetrying = false, isPutOff = false

    /// - Parameter url: nil keeps nothing on disk.
    init(url: URL?, name: Phrase, retry: TimeInterval = 30) {
        file = url.map(RowFile.init); self.name = name; self.retry = retry
    }

    func load() -> [Row] {
        guard let file else { return [] }
        let found = file.read()
        if found.isUnreadable {
            file.warn(Phrase("\(name.turkish): eski dosya okunamadı, yenisi başladı. Eski dosya saklandı.",
                             "\(name.english): the old file could not be read. A new one was started, the old one was kept."))
        } else if found.skipped > 0 {
            let n = found.skipped
            file.warn(Phrase("\(name.turkish): okunamayan \(n) satır atlandı. Eski dosya saklandı.",
                             "\(name.english): \(Words.count(n, "row")) could not be read and \(n == 1 ? "was" : "were") skipped. The old file was kept."))
        }
        readProblem = file.warning
        rows = found.rows
        // Written without the damaged rows, so that the next launch does not find them again.
        if found.skipped > 0 { change += 1; write() }
        return rows
    }

    /// - Parameters:
    ///   - now: calendar time or any other clock of the caller, only for `interval`.
    ///   - interval: put the write off when the last one was less than this ago. It goes out with the next write or `flush()`,
    ///     or by itself after `interval`: iOS may close the app without a word.
    func put(_ rows: [Row], now: TimeInterval? = nil, interval: TimeInterval = 0) {
        self.rows = rows; change += 1
        if let now {
            // A clock that was set back must not hold up the writing.
            guard now - lastWrite >= interval || now < lastWrite else {
                putOff(interval)
                return
            }
            lastWrite = now
        }
        write()
    }

    private func putOff(_ interval: TimeInterval) {
        guard !isPutOff else { return }
        isPutOff = true
        let before = lastWrite
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPutOff = false
                guard self.onDisk != self.change else { return }
                // Rows that still grow were written meanwhile; only the last change has nobody else.
                if self.lastWrite == before { self.write() } else { self.putOff(interval) }
            }
        }
    }

    func flush() {
        guard let file, onDisk != change else { return }
        finished(change, file.writeNow(rows))
    }

    func deleteAll() {
        rows = []; change += 1; onDisk = change; reported = change; lastWrite = -.infinity
        writeProblem = nil; readProblem = nil
        if let file, !file.delete() {
            writeProblem = Phrase("\(name.turkish) silinemedi.", "\(name.english) could not be deleted.")
        }
        changed(problem)
    }

    func checkCanSave() async -> Phrase? {
        guard let file else { return nil }
        let error = await file.tryOut()
        if error == nil, onDisk != change { write() } else { set(error.map(text)) }
        return error.map(text)
    }

    func dismissReadProblem() {
        guard readProblem != nil else { return }
        file?.clearWarning(); readProblem = nil
        changed(problem)
    }

    /// Lets writes that were already handed over finish, without starting new ones. For tests.
    func settle() { file?.wait() }

    private func write() {
        guard let file else { onDisk = change; return }
        let number = change
        file.write(rows) { [weak self] error in
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.finished(number, error) } }
        }
    }

    private func finished(_ number: Int, _ error: Error?) {
        // An old result arriving after a newer one says nothing any more.
        guard number > reported || (number == reported && number != onDisk) else { return }
        reported = number
        if let error {
            set(text(error))
            // Space may come back without a new event.
            guard !isRetrying else { return }
            isRetrying = true
            DispatchQueue.main.asyncAfter(deadline: .now() + retry) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isRetrying = false
                    if self.onDisk != self.change { self.write() }
                }
            }
        } else {
            onDisk = number
            set(nil)
        }
    }

    private func set(_ p: Phrase?) {
        guard writeProblem != p else { return }
        writeProblem = p
        changed(problem)
    }

    private func text(_ error: Error) -> Phrase {
        Storage.isFull(error)
            ? Phrase("Telefonda yer yok. \(name.turkish) kaydedilemiyor, yer aç.", "The phone is full. \(name.english) cannot be saved. Free up some space.")
            : Phrase("\(name.turkish) kaydedilemedi.", "\(name.english) could not be saved.")
    }
}

/// The file itself. `queue` serialises everything after the first read.
private final class RowFile<Row: Codable & Sendable>: @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "duvar.rows", qos: .utility)
    init(_ url: URL) { self.url = url }

    // MARK: Reading

    /// One element of the array; a row that cannot be read does not take the others with it.
    private struct Kept: Decodable {
        let row: Row?
        init(from decoder: any Decoder) { row = try? Row(from: decoder) }
    }

    func read() -> (rows: [Row], skipped: Int, isUnreadable: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else { return ([], 0, false) }
        guard let data = try? Data(contentsOf: url) else { setAside(moving: true); return ([], 0, true) }
        let all: [Row?]
        var isCut = false
        if let whole = try? JSONDecoder().decode([Kept].self, from: data) {
            all = whole.map(\.row)
        } else {
            // Not JSON as a whole: damaged or cut off. Each row has a line of its own.
            isCut = true
            all = data.split(separator: UInt8(ascii: "\n")).compactMap { line -> Row?? in
                var line = line
                if line.last == UInt8(ascii: ",") { line.removeLast() }
                if line.elementsEqual("[".utf8) || line.elementsEqual("]".utf8) { return nil }
                return .some(try? JSONDecoder().decode(Row.self, from: Data(line)))
            }
        }
        // Cut off between two rows, every row left can be read and some are still gone.
        let rows = all.compactMap(\.self), skipped = max(all.count - rows.count, isCut ? 1 : 0)
        let isUnreadable = rows.isEmpty && skipped > 0
        if skipped > 0 { setAside(moving: isUnreadable) }
        return (rows, isUnreadable ? 0 : skipped, isUnreadable)
    }

    /// Keeps the damaged file for inspection, next to earlier ones.
    private func setAside(moving: Bool) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd-HHmmss"
        let base = url.path + "." + f.string(from: .now)
        let target = (1...50).lazy.map { URL(filePath: base + ($0 == 1 ? "" : "-\($0)") + ".bozuk") }
            .first { !FileManager.default.fileExists(atPath: $0.path) }
        guard let target else { return }
        if moving { try? FileManager.default.moveItem(at: url, to: target) } else { try? FileManager.default.copyItem(at: url, to: target) }
        Storage.excludeFromBackup(target)
    }

    // MARK: The note about lost rows survives a relaunch until the user has seen it

    private var note: URL { url.appendingPathExtension("uyari") }
    var warning: Phrase? { (try? Data(contentsOf: note)).flatMap { try? JSONDecoder().decode(Phrase.self, from: $0) } }
    func warn(_ p: Phrase) { try? Storage.write(JSONEncoder().encode(p), to: note) }
    func clearWarning() { try? FileManager.default.removeItem(at: note) }

    // MARK: Writing

    func write(_ rows: [Row], done: @escaping @Sendable (Error?) -> Void) { queue.async { done(self.put(rows)) } }
    func writeNow(_ rows: [Row]) -> Error? { queue.sync { put(rows) } }
    func wait() { queue.sync {} }

    private func put(_ rows: [Row]) -> Error? {
        do {
            let encoder = JSONEncoder()
            var data = Data("[\n".utf8)
            for (i, row) in rows.enumerated() {
                if i > 0 { data.append(contentsOf: ",\n".utf8) }
                data.append(try encoder.encode(row))
            }
            data.append(contentsOf: "\n]\n".utf8)
            try Storage.write(data, to: url)
            return nil
        } catch { return error }
    }

    func tryOut() async -> Error? {
        await withCheckedContinuation { done in
            queue.async {
                let test = self.url.appendingPathExtension("deneme")
                let result = Result { try Storage.write(Data(count: Storage.reserve), to: test) }
                try? FileManager.default.removeItem(at: test)
                if case .failure(let error) = result { done.resume(returning: error) } else { done.resume(returning: nil) }
            }
        }
    }

    /// True when nothing is left.
    func delete() -> Bool {
        queue.sync {
            let folder = url.deletingLastPathComponent(), name = url.lastPathComponent
            let own = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { f in
                f == name || f.hasPrefix(name + ".") && [".bozuk", ".uyari"].contains { f.hasSuffix($0) }
            }
            return own.map { (try? FileManager.default.removeItem(at: folder.appending(path: $0))) != nil }.allSatisfy(\.self)
        }
    }
}

/// How this app writes files: whole or not at all, readable while the phone is locked, not in the backup.
enum Storage {
    /// Room for a night of events and then some.
    static let reserve = 1 << 20

    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = .atomic
        #if os(iOS)
        // Guard mode must be able to write while the phone is locked.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: url, options: options)
        excludeFromBackup(url)
    }
    static func excludeFromBackup(_ url: URL) {
        var target = url, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }
    static func isFull(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain, e.code == NSFileWriteOutOfSpaceError { return true }
        if e.domain == NSPOSIXErrorDomain, e.code == Int(ENOSPC) || e.code == Int(EDQUOT) { return true }
        return e.underlyingErrors.contains(where: isFull)
    }
}
