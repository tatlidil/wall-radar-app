import Foundation

/// The scan the viewer sent, kept on the room phone so that it finds its place again by itself after a restart.
/// One file holds id and map, so the two can never belong to different scans.
public struct RoomMapStore: Sendable {
    private let folder: URL
    private var url: URL { folder.appending(path: "room.map") }
    public init(folder: URL) { self.folder = folder }
    public static var standard: RoomMapStore { RoomMapStore(folder: .applicationSupportDirectory.appending(path: "Link", directoryHint: .isDirectory)) }

    public func save(_ map: Data, id: UUID) throws {
        // Without room for the new map the old one goes too: it belongs to a scan the viewer has replaced.
        delete()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The plan of a home stays out of backups, like the scan on the viewer.
        var folder = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = .atomic
        #endif
        try (withUnsafeBytes(of: id.uuid) { Data($0) } + map).write(to: url, options: options)
    }

    public func load() -> (id: UUID, map: Data)? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 16 else { return nil }
        return (data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }, data.dropFirst(16))
    }

    public func delete() { try? FileManager.default.removeItem(at: url) }
}
