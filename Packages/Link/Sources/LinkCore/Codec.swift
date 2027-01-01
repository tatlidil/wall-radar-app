import Foundation
import simd
import RadarKit

public enum WireError: Error, Equatable {
    case badMagic, unsupportedVersion(UInt8), unknownType(UInt8), tooLarge(Int), truncated, trailingBytes(Int)
    case invalid(String)
}

struct ByteWriter {
    private(set) var data = Data()
    mutating func u8(_ value: UInt8) { data.append(value) }
    mutating func integer<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
    mutating func float(_ value: Float) throws { guard value.isFinite else { throw WireError.invalid("float") }; integer(value.bitPattern) }
    mutating func double(_ value: Double) throws { guard value.isFinite else { throw WireError.invalid("double") }; integer(value.bitPattern) }
    mutating func uuid(_ value: UUID) { withUnsafeBytes(of: value.uuid) { data.append(contentsOf: $0) } }
    mutating func bytes(_ value: Data) { data.append(value) }
    mutating func point(_ value: SIMD3<Float>) throws { try float(value.x); try float(value.y); try float(value.z) }
}

/// Reads exactly what was written: every overrun, odd enum value, non-finite number or leftover byte is an error.
struct ByteReader {
    private let data: Data
    private var offset: Data.Index
    init(_ data: Data) { self.data = data; offset = data.startIndex }
    var remaining: Int { data.endIndex - offset }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw WireError.truncated }
        defer { offset += count }
        return data.subdata(in: offset..<offset + count)
    }
    mutating func integer<T: FixedWidthInteger>(_: T.Type = T.self) throws -> T {
        try bytes(MemoryLayout<T>.size).reduce(T.zero) { ($0 << 8) | T(truncatingIfNeeded: $1) }
    }
    mutating func u8() throws -> UInt8 { try integer() }
    mutating func float(_ range: ClosedRange<Float>, _ name: String) throws -> Float {
        let value = Float(bitPattern: try integer())
        guard value.isFinite, range.contains(value) else { throw WireError.invalid(name) }
        return value
    }
    mutating func time(_ name: String) throws -> Double {
        let value = Double(bitPattern: try integer())
        guard value.isFinite, abs(value) < 1e11 else { throw WireError.invalid(name) }
        return value
    }
    mutating func uuid() throws -> UUID {
        let b = [UInt8](try bytes(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
    mutating func bool(_ name: String) throws -> Bool {
        switch try u8() { case 0: false; case 1: true; default: throw WireError.invalid(name) }
    }
    mutating func choice<T: RawRepresentable>(_: T.Type, _ name: String) throws -> T where T.RawValue == UInt8 {
        guard let value = T(rawValue: try u8()) else { throw WireError.invalid(name) }
        return value
    }
    mutating func count(max: Int, _ name: String) throws -> Int {
        let value = Int(try u8())
        guard value <= max else { throw WireError.invalid(name) }
        return value
    }
    /// Positions more than a kilometre away are nonsense inside a home.
    mutating func point(_ name: String) throws -> SIMD3<Float> {
        SIMD3(try float(-1000...1000, name), try float(-1000...1000, name), try float(-1000...1000, name))
    }
    func finish() throws { guard remaining == 0 else { throw WireError.trailingBytes(remaining) } }
}

/// Frame = "WR", framing version, message type, payload length (UInt32, big endian), payload.
enum Codec {
    static let headerLength = 8
    static let magic: [UInt8] = [0x57, 0x52]
    static let framingVersion: UInt8 = 1

    enum Kind: UInt8 {
        case hello = 1, goodbye, ping, pong, frame, status, mapOffer, mapChunk, mapProgress, mapResult, requestFloorPoints, floorPoints
        /// The limit applies before a single payload byte is buffered.
        var maxPayload: Int { self == .mapChunk ? LinkProtocol.mapChunkBytes + 32 : LinkProtocol.maxControlPayload }
    }

    static func parseHeader(_ header: Data) throws -> (kind: Kind, length: Int) {
        var reader = ByteReader(header)
        guard try reader.u8() == magic[0], try reader.u8() == magic[1] else { throw WireError.badMagic }
        let version = try reader.u8()
        guard version == framingVersion else { throw WireError.unsupportedVersion(version) }
        let type = try reader.u8()
        guard let kind = Kind(rawValue: type) else { throw WireError.unknownType(type) }
        let length = Int(try reader.integer(UInt32.self))
        try reader.finish()
        guard length <= kind.maxPayload else { throw WireError.tooLarge(length) }
        return (kind, length)
    }

    static func encode(_ message: LinkMessage) throws -> Data {
        var w = ByteWriter()
        let kind: Kind
        switch message {
        case .hello(let hello):
            kind = .hello
            w.integer(hello.version); w.u8(hello.role.rawValue); w.uuid(hello.deviceID)
            let name = Data(truncated(hello.name).utf8)
            w.u8(UInt8(name.count)); w.bytes(name)
        case .goodbye(let reason): kind = .goodbye; w.u8(reason.rawValue)
        case .ping(let sequence, let sent): kind = .ping; w.integer(sequence); try w.double(sent)
        case .pong(let sequence, let pingSent, let received, let sent):
            kind = .pong; w.integer(sequence); try w.double(pingSent); try w.double(received); try w.double(sent)
        case .frame(let frame): kind = .frame; try write(frame, to: &w)
        case .status(let s):
            kind = .status
            w.u8(s.camera.rawValue); w.u8(s.light.rawValue); w.u8(s.heat.rawValue); w.u8(s.position.rawValue)
            w.u8(s.floor.rawValue); w.u8(s.hasLiDAR ? 1 : 0); try w.float(s.analysisRate)
        case .mapOffer(let offer):
            kind = .mapOffer
            guard offer.digest.count == 32 else { throw WireError.invalid("digest") }
            w.uuid(offer.id); w.integer(offer.byteCount); w.bytes(offer.digest)
        case .mapChunk(let id, let index, let data): kind = .mapChunk; w.uuid(id); w.integer(index); w.bytes(data)
        case .mapProgress(let id, let bytes): kind = .mapProgress; w.uuid(id); w.integer(bytes)
        case .mapResult(let id, let outcome): kind = .mapResult; w.uuid(id); w.u8(outcome.rawValue)
        case .requestFloorPoints: kind = .requestFloorPoints
        case .floorPoints(let epoch, let points):
            kind = .floorPoints
            guard points.count <= 8 else { throw WireError.invalid("points") }
            w.uuid(epoch); w.u8(UInt8(points.count)); for point in points { try w.point(point) }
        }
        guard w.data.count <= kind.maxPayload else { throw WireError.tooLarge(w.data.count) }
        var out = ByteWriter()
        out.bytes(Data(magic)); out.u8(framingVersion); out.u8(kind.rawValue); out.integer(UInt32(w.data.count))
        out.bytes(w.data)
        return out.data
    }

    static func decode(_ kind: Kind, payload: Data) throws -> LinkMessage {
        var r = ByteReader(payload)
        let message: LinkMessage
        switch kind {
        case .hello:
            let version: UInt16 = try r.integer(), role = try r.choice(Hello.Role.self, "role"), id = try r.uuid()
            let name = try r.bytes(try r.count(max: LinkProtocol.maxNameBytes, "name"))
            guard let text = String(data: name, encoding: .utf8) else { throw WireError.invalid("name") }
            // Shown on screen, so no line breaks or direction overrides from the other side.
            let clean = String(String.UnicodeScalarView(text.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }))
            message = .hello(Hello(version: version, role: role, deviceID: id, name: clean))
        case .goodbye: message = .goodbye(try r.choice(GoodbyeReason.self, "reason"))
        case .ping: message = .ping(sequence: try r.integer(), sent: try r.time("sent"))
        case .pong:
            message = .pong(sequence: try r.integer(), pingSent: try r.time("pingSent"), received: try r.time("received"), sent: try r.time("sent"))
        case .frame: message = .frame(try readFrame(&r))
        case .status:
            message = .status(NodeStatus(
                camera: try r.choice(NodeStatus.Camera.self, "camera"), light: try r.choice(NodeStatus.Light.self, "light"),
                heat: try r.choice(NodeStatus.Heat.self, "heat"), position: try r.choice(NodeStatus.Position.self, "position"),
                floor: try r.choice(NodeStatus.Floor.self, "floor"), hasLiDAR: try r.bool("lidar"),
                analysisRate: try r.float(0...120, "rate")))
        case .mapOffer:
            let id = try r.uuid(), count: UInt32 = try r.integer(), digest = try r.bytes(32)
            guard count > 0 else { throw WireError.invalid("byteCount") }
            message = .mapOffer(MapOffer(id: id, byteCount: count, digest: digest))
        case .mapChunk:
            let id = try r.uuid(), index: UInt32 = try r.integer()
            guard (1...LinkProtocol.mapChunkBytes).contains(r.remaining) else { throw WireError.invalid("chunk") }
            message = .mapChunk(id: id, index: index, data: try r.bytes(r.remaining))
        case .mapProgress: message = .mapProgress(id: try r.uuid(), receivedBytes: try r.integer())
        case .mapResult: message = .mapResult(id: try r.uuid(), outcome: try r.choice(MapOutcome.self, "outcome"))
        case .requestFloorPoints: message = .requestFloorPoints
        case .floorPoints:
            let epoch = try r.uuid(), count = try r.count(max: 8, "points")
            message = .floorPoints(epoch: epoch, points: try (0..<count).map { _ in try r.point("point") })
        }
        try r.finish()
        return message
    }

    /// Cuts at a character boundary so the result is valid UTF-8 within the limit.
    static func truncated(_ name: String) -> String {
        var name = name
        while name.utf8.count > LinkProtocol.maxNameBytes { name.removeLast() }
        return name
    }

    private static func write(_ frame: SubjectFrame, to w: inout ByteWriter) throws {
        guard frame.subjects.count <= LinkProtocol.maxSubjects, frame.unplaced.count <= LinkProtocol.maxSubjects else { throw WireError.invalid("subjects") }
        w.integer(frame.sequence); try w.double(frame.time)
        switch frame.space {
        case .local(let epoch): w.u8(0); w.uuid(epoch)
        case .shared(let mapID): w.u8(1); w.uuid(mapID)
        }
        try w.point(frame.cameraPosition); try w.float(frame.cameraHeading.x); try w.float(frame.cameraHeading.y)
        w.u8(UInt8(frame.subjects.count))
        for item in frame.subjects {
            let t = item.tracked
            guard t.outline.count <= LinkProtocol.maxOutlinePoints else { throw WireError.invalid("outline") }
            w.uuid(t.id); w.u8(code(t.subject)); try w.point(t.position); try w.float(t.height)
            try w.float(t.outlineBottom); try w.float(t.outlineTop)
            try w.double(t.time); try w.float(t.confidence)
            w.u8(item.width == nil ? 0 : 1); if let width = item.width { try w.float(width) }
            w.u8(item.speed == nil ? 0 : 1); if let speed = item.speed { try w.float(speed) }
            w.u8(UInt8(t.outline.count))
            for p in t.outline { try w.float(p.x); try w.float(p.y) }
        }
        w.u8(UInt8(frame.unplaced.count))
        for item in frame.unplaced { w.u8(code(item.subject)); w.u8(item.reason.rawValue) }
    }

    private static func readFrame(_ r: inout ByteReader) throws -> SubjectFrame {
        let sequence: UInt32 = try r.integer(), time = try r.time("time")
        let space: SpatialFrame
        switch try r.u8() {
        case 0: space = .local(epoch: try r.uuid())
        case 1: space = .shared(mapID: try r.uuid())
        default: throw WireError.invalid("space")
        }
        let camera = try r.point("camera"), heading = SIMD2(try r.float(-1.01...1.01, "heading"), try r.float(-1.01...1.01, "heading"))
        let subjects = try (0..<(try r.count(max: LinkProtocol.maxSubjects, "subjects"))).map { _ -> PlacedSubject in
            let id = try r.uuid(), kind = try subject(r.u8()), position = try r.point("position")
            let height = try r.float(0...3, "height")
            let bottom = try r.float(0...3, "outlineBottom"), top = try r.float(0...3, "outlineTop")
            let seen = try r.time("time"), confidence = try r.float(0...1, "confidence")
            let width = try r.bool("hasWidth") ? try r.float(0...4, "width") : nil
            let speed = try r.bool("hasSpeed") ? try r.float(0...50, "speed") : nil
            let outline = try (0..<(try r.count(max: LinkProtocol.maxOutlinePoints, "outline"))).map { _ in
                SIMD2(try r.float(-0.501...0.501, "outline.x"), try r.float(-0.001...1.001, "outline.y"))
            }
            // Fewer than three points is not a shape.
            guard outline.isEmpty || outline.count >= 3 else { throw WireError.invalid("outline") }
            guard outline.isEmpty ? top >= bottom : top > bottom else { throw WireError.invalid("outlineTop") }
            return PlacedSubject(tracked: TrackedSubject(id: id, subject: kind, position: position, height: height, outline: outline,
                                                         time: seen, confidence: confidence, outlineBottom: bottom, outlineTop: top), width: width, speed: speed)
        }
        let unplaced = try (0..<(try r.count(max: LinkProtocol.maxSubjects, "unplaced"))).map { _ in
            UnplacedSubject(subject: try subject(r.u8()), reason: try r.choice(UnplacedSubject.Reason.self, "reason"))
        }
        return SubjectFrame(sequence: sequence, time: time, space: space, cameraPosition: camera, cameraHeading: heading,
                            subjects: subjects, unplaced: unplaced)
    }

    private static func code(_ subject: Subject) -> UInt8 { switch subject { case .person: 1; case .cat: 2; case .dog: 3 } }
    private static func subject(_ code: UInt8) throws -> Subject {
        switch code { case 1: .person; case 2: .cat; case 3: .dog; default: throw WireError.invalid("subject") }
    }
}

/// Turns a byte stream cut at arbitrary places back into messages. After an error the stream is unusable.
struct FrameParser {
    private var buffer = Data()

    mutating func append(_ data: Data) throws -> [LinkMessage] {
        buffer.append(data)
        var messages: [LinkMessage] = []
        var offset = buffer.startIndex
        while buffer.endIndex - offset >= Codec.headerLength {
            let (kind, length) = try Codec.parseHeader(buffer.subdata(in: offset..<offset + Codec.headerLength))
            let start = offset + Codec.headerLength
            guard buffer.endIndex - start >= length else { break }
            messages.append(try Codec.decode(kind, payload: buffer.subdata(in: start..<start + length)))
            offset = start + length
        }
        buffer = offset == buffer.endIndex ? Data() : buffer.subdata(in: offset..<buffer.endIndex)
        return messages
    }
}
