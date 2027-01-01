import Foundation
import simd
import RadarKit

/// A block of the saved mesh. Millimetre positions relative to `origin`, 16-bit indices.
public struct PackedChunk: Codable, Sendable, Equatable {
    public var origin: SIMD3<Float>
    /// Int16 x 3 per vertex, little endian, millimetres.
    public var vertices: Data
    /// UInt16 x 3 per face, little endian.
    public var indices: Data
    /// UInt8 per face, SurfaceClass.
    public var classes: Data

    public var vertexCount: Int { vertices.count / 6 }
    public var faceCount: Int { classes.count }
}

/// A room as marked by the user while standing in it.
public struct MappedRoom: Codable, Sendable, Equatable, Identifiable {
    public var room: Room
    /// Phone positions at the moment of "Bu odadayım", AR world frame.
    public var marks: [SIMD3<Float>]
    public var id: UUID { room.id }
    public init(room: Room, marks: [SIMD3<Float>]) { self.room = room; self.marks = marks }
}

/// One saved walk through the home. Geometry of that moment, never live.
public struct RoomScan: Codable, Sendable, Equatable {
    public var id: UUID
    /// Seconds since reference date.
    public var scannedAt: TimeInterval
    /// Edge of the decimation grid in metres.
    public var voxel: Float
    public var chunks: [PackedChunk]
    public var rooms: [MappedRoom]
    /// Median ARLightEstimate.ambientIntensity during the scan; used to explain a failed relocalisation.
    public var light: Float?
    public var simulated: Bool

    public init(id: UUID = UUID(), scannedAt: TimeInterval, mesh: ScanMesh, voxel: Float, rooms: [MappedRoom],
                light: Float? = nil, simulated: Bool = false) {
        self.id = id; self.scannedAt = scannedAt; self.voxel = voxel; self.rooms = rooms
        self.light = light; self.simulated = simulated
        self.chunks = MeshPacker.pack(mesh)
    }

    public var faceCount: Int { chunks.reduce(0) { $0 + $1.faceCount } }
    public func mesh() -> ScanMesh { MeshPacker.unpack(chunks) }
}

public enum MeshPacker {
    /// Whole millimetres, so a vertex shared by two blocks unpacks to the same millimetre in both.
    public static let blockSize: Float = 2

    public static func pack(_ mesh: ScanMesh) -> [PackedChunk] {
        var blocks: [SIMD3<Int32>: [Int]] = [:]
        for f in mesh.faces.indices {
            let (a, b, c) = mesh.corners(f)
            let k = ((a + b + c) / 3 / blockSize).rounded(.down)
            blocks[SIMD3<Int32>(k), default: []].append(f)
        }
        var out: [PackedChunk] = []
        for key in blocks.keys.sorted(by: { ($0.x, $0.y, $0.z) < ($1.x, $1.y, $1.z) }) {
            let origin = SIMD3<Float>(key) * blockSize
            var v: [Int16] = [], idx: [UInt16] = [], cls: [UInt8] = []
            var local: [UInt32: UInt16] = [:]
            func flush() {
                guard !cls.isEmpty else { return }
                out.append(PackedChunk(origin: origin, vertices: data(v), indices: data(idx), classes: Data(cls)))
                v = []; idx = []; cls = []; local = [:]
            }
            for f in blocks[key]! {
                if local.count > 65_000 { flush() }
                let t = mesh.faces[f]
                for i in [t.x, t.y, t.z] {
                    if let l = local[i] { idx.append(l); continue }
                    let q = simd_clamp(((mesh.positions[Int(i)] - origin) * 1000).rounded(.toNearestOrEven),
                                       SIMD3(repeating: -32_767), SIMD3(repeating: 32_767))
                    let l = UInt16(v.count / 3)
                    v.append(Int16(q.x)); v.append(Int16(q.y)); v.append(Int16(q.z))
                    local[i] = l; idx.append(l)
                }
                cls.append(mesh.classes[f].rawValue)
            }
            flush()
        }
        return out
    }

    public static func unpack(_ c: PackedChunk) -> ScanMesh {
        let v: [Int16] = array(c.vertices), i: [UInt16] = array(c.indices)
        var m = ScanMesh()
        m.positions.reserveCapacity(c.vertexCount); m.faces.reserveCapacity(c.faceCount)
        for k in stride(from: 0, to: v.count - 2, by: 3) {
            m.positions.append(c.origin + SIMD3(Float(v[k]), Float(v[k + 1]), Float(v[k + 2])) / 1000)
        }
        for k in stride(from: 0, to: i.count - 2, by: 3) {
            m.faces.append(SIMD3(UInt32(i[k]), UInt32(i[k + 1]), UInt32(i[k + 2])))
        }
        m.classes = c.classes.map { SurfaceClass(rawValue: $0) ?? .none }
        return m
    }

    /// Joins all blocks and welds the vertices they share.
    public static func unpack(_ chunks: [PackedChunk]) -> ScanMesh {
        var out = ScanMesh()
        var weld: [SIMD3<Int32>: UInt32] = [:]
        for c in chunks {
            let m = unpack(c)
            let map = m.positions.map { p -> UInt32 in
                let k = SIMD3<Int32>((p * 1000).rounded(.toNearestOrEven))
                if let i = weld[k] { return i }
                let i = UInt32(out.positions.count)
                weld[k] = i; out.positions.append(p)
                return i
            }
            for (f, t) in m.faces.enumerated() {
                let n = SIMD3(map[Int(t.x)], map[Int(t.y)], map[Int(t.z)])
                guard n.x != n.y, n.y != n.z, n.x != n.z else { continue }
                out.faces.append(n); out.classes.append(m.classes[f])
            }
        }
        return out
    }

    static func data<T: FixedWidthInteger>(_ a: [T]) -> Data { a.map(\.littleEndian).withUnsafeBytes { Data($0) } }
    static func array<T: FixedWidthInteger>(_ d: Data) -> [T] {
        let n = d.count / MemoryLayout<T>.size
        return [T](unsafeUninitializedCapacity: n) { buf, count in
            _ = d.copyBytes(to: buf, count: n * MemoryLayout<T>.size)
            for i in 0..<n { buf[i] = T(littleEndian: buf[i]) }
            count = n
        }
    }
}

/// File format: "DXR" + version byte, then LZFSE over a binary property list of RoomScan.
public enum ScanCodec {
    public enum Failure: Error, Equatable { case notAScan, newerVersion(UInt8), damaged }
    static let magic: [UInt8] = [0x44, 0x58, 0x52]
    static let version: UInt8 = 1

    public static func encode(_ scan: RoomScan) throws -> Data {
        let e = PropertyListEncoder(); e.outputFormat = .binary
        let body = try (e.encode(scan) as NSData).compressed(using: .lzfse) as Data
        return Data(magic + [version]) + body
    }

    public static func decode(_ data: Data) throws -> RoomScan {
        guard data.count > 4, Array(data.prefix(3)) == magic else { throw Failure.notAScan }
        let v = data[data.startIndex + 3]
        guard v == version else { throw Failure.newerVersion(v) }
        let scan: RoomScan
        do {
            let raw = try (Data(data.dropFirst(4)) as NSData).decompressed(using: .lzfse) as Data
            scan = try PropertyListDecoder().decode(RoomScan.self, from: raw)
        } catch { throw Failure.damaged }
        for c in scan.chunks {
            guard c.vertices.count % 6 == 0, c.indices.count == c.classes.count * 6,
                  c.origin.x.isFinite, c.origin.y.isFinite, c.origin.z.isFinite else { throw Failure.damaged }
            let n = c.vertexCount
            let idx: [UInt16] = MeshPacker.array(c.indices)
            guard idx.allSatisfy({ Int($0) < n }) else { throw Failure.damaged }
        }
        return scan
    }
}

/// What an earlier walk through the home has left behind.
public enum UnfinishedWalk: Sendable, Equatable {
    /// It can be continued. Time of the last draft and the rooms marked by then.
    case draft(savedAt: TimeInterval, rooms: [String])
    /// The app was closed before anything of it could be kept.
    case lost
}

/// Keeps the scan and the opaque ARWorldMap bytes as one pair: either both are replaced or neither.
/// Next to it at most one draft of an unfinished walk, as the same kind of pair.
public struct ScanStore: Sendable {
    public let root: URL
    private var current: URL { root.appending(path: "current", directoryHint: .isDirectory) }
    private var draft: URL { root.appending(path: "draft", directoryHint: .isDirectory) }
    /// Exists from the start of a walk until it is saved or given up.
    private var walkFlag: URL { root.appending(path: "walk") }
    private static func scan(in folder: URL) -> URL { folder.appending(path: "scan.dxr") }
    private static func map(in folder: URL) -> URL { folder.appending(path: "world.map") }

    public init(root: URL) { self.root = root }
    public static var standard: ScanStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ScanStore(root: base.appending(path: "Xray", directoryHint: .isDirectory))
    }

    /// Readable only while the phone is unlocked, but a save that is under way when it gets locked can still finish.
    private static let options: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]

    private func makeRoot() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // The plan of a home stays out of iCloud backups.
        var r = root; var v = URLResourceValues(); v.isExcludedFromBackup = true
        try? r.setResourceValues(v)
    }

    private func write(_ scan: RoomScan, _ worldMap: Data, to folder: URL) throws {
        let fm = FileManager.default
        try makeRoot()
        clean()
        let next = root.appending(path: "next-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: next, withIntermediateDirectories: true)
        do {
            try ScanCodec.encode(scan).write(to: Self.scan(in: next), options: Self.options)
            try worldMap.write(to: Self.map(in: next), options: Self.options)
            if fm.fileExists(atPath: folder.path) {
                _ = try fm.replaceItemAt(folder, withItemAt: next)
            } else {
                try fm.moveItem(at: next, to: folder)
            }
        } catch {
            try? fm.removeItem(at: next)
            throw error
        }
    }

    /// Removes what a save left behind that was cut off: each one can hold the whole plan of the home. At launch, and
    /// never while a save is running.
    public func clean() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix("next-") { try? fm.removeItem(at: root.appending(path: name)) }
    }

    /// The finished scan. Its walk is over, so the draft goes.
    public func save(_ scan: RoomScan, worldMap: Data) throws {
        try write(scan, worldMap, to: current)
        endWalk()
    }
    /// For renamed rooms; the world map stays.
    public func update(_ scan: RoomScan) throws { try ScanCodec.encode(scan).write(to: Self.scan(in: current), options: Self.options) }

    /// nil when nothing was saved yet.
    public func loadScan() throws -> RoomScan? { try load(current) }
    private func load(_ folder: URL) throws -> RoomScan? {
        let url = Self.scan(in: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try ScanCodec.decode(Data(contentsOf: url))
    }
    public func loadWorldMap() -> Data? { try? Data(contentsOf: Self.map(in: current), options: .mappedIfSafe) }

    /// Everything, also an unfinished walk and leftovers: after this no plan of the home is on the phone.
    public func delete() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    // MARK: Unfinished walk

    /// A new walk replaces an unfinished one.
    public func beginWalk() {
        endWalk()
        try? makeRoot()
        try? Data().write(to: walkFlag)
    }
    /// `scan.id` is that of the walk; the finished scan gets the same.
    public func saveDraft(_ scan: RoomScan, worldMap: Data) throws { try write(scan, worldMap, to: draft) }
    public func loadDraft() throws -> (scan: RoomScan, worldMap: Data)? {
        guard let scan = try load(draft) else { return nil }
        return (scan, try Data(contentsOf: Self.map(in: draft), options: .mappedIfSafe))
    }
    public func endWalk() {
        for url in [draft, walkFlag] { try? FileManager.default.removeItem(at: url) }
    }

    /// Asked once at launch. A walk that is lost is reported once.
    public func unfinishedWalk() -> UnfinishedWalk? {
        do {
            if let scan = try load(draft) {
                // The app was closed between saving the scan and removing its draft.
                if scan.id == (try? loadScan())?.id { endWalk(); return nil }
                return .draft(savedAt: scan.scannedAt, rooms: scan.rooms.map(\.room.name))
            }
        } catch is ScanCodec.Failure {
            endWalk()
            return .lost
        } catch {
            // The phone is locked, for example. Nothing is known, so nothing is thrown away.
            return nil
        }
        guard FileManager.default.fileExists(atPath: walkFlag.path) else { return nil }
        endWalk()
        return .lost
    }
}
