import Foundation
import CryptoKit

/// Viewer side: cuts a world map into chunks.
struct MapSender: Sendable {
    let offer: MapOffer
    private let data: Data
    private(set) var nextIndex: UInt32 = 0

    init(data: Data) throws {
        guard !data.isEmpty, data.count <= LinkProtocol.maxMapBytes else { throw WireError.tooLarge(data.count) }
        self.data = data
        let digest = Data(SHA256.hash(data: data))
        offer = MapOffer(id: MapOffer.id(digest: digest), byteCount: UInt32(data.count), digest: digest)
    }

    mutating func next() -> LinkMessage? {
        let start = Int(nextIndex) * LinkProtocol.mapChunkBytes
        guard start < data.count else { return nil }
        defer { nextIndex += 1 }
        let end = min(start + LinkProtocol.mapChunkBytes, data.count)
        return .mapChunk(id: offer.id, index: nextIndex, data: data.subdata(in: data.startIndex + start..<data.startIndex + end))
    }
}

/// A map that is ready to be sent. Making one reads the whole map, so do it away from the main thread.
public struct OutgoingMap: Sendable {
    let sender: MapSender
    /// The id under which the room phone will report positions once it has recognised the room.
    public var id: UUID { sender.offer.id }
    public init(_ data: Data) throws { sender = try MapSender(data: data) }
}

public extension MapOffer {
    /// The same map always has the same id. So the viewer knows its own scan again in what the room phone reports, also
    /// after either app was started anew. To a room phone the id is just an id, as before.
    static func id(for map: Data) -> UUID { id(digest: Data(SHA256.hash(data: map))) }

    internal static func id(digest: Data) -> UUID {
        var b = [UInt8](digest.prefix(16))
        b[6] = b[6] & 0x0F | 0x80; b[8] = b[8] & 0x3F | 0x80 // UUID version 8: made by the application's own rule
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}

/// Room phone side: accepts chunks strictly in order and checks the digest at the end. In memory only.
struct MapReceiver {
    let offer: MapOffer
    private(set) var data = Data()
    private var nextIndex: UInt32 = 0

    enum Failure: Error, Equatable { case tooLarge, unexpectedChunk, corrupted }

    init(offer: MapOffer) throws {
        guard offer.byteCount > 0, offer.byteCount <= LinkProtocol.maxMapBytes else { throw Failure.tooLarge }
        self.offer = offer
    }

    /// Returns the whole map once complete and intact.
    mutating func add(id: UUID, index: UInt32, chunk: Data) throws -> Data? {
        let expected = min(LinkProtocol.mapChunkBytes, Int(offer.byteCount) - data.count)
        guard id == offer.id, index == nextIndex, chunk.count == expected, expected > 0 else { throw Failure.unexpectedChunk }
        data.append(chunk)
        nextIndex += 1
        guard data.count == Int(offer.byteCount) else { return nil }
        guard Data(SHA256.hash(data: data)) == offer.digest else { throw Failure.corrupted }
        return data
    }
}
