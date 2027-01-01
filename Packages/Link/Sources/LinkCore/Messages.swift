import Foundation
import simd
import RadarKit

public enum LinkProtocol {
    /// 2: outlines carry the heights they were seen at, and an unknown speed is said to be unknown.
    public static let version: UInt16 = 2
    public static let serviceType = "_wallradar._tcp"
    static let maxSubjects = 16
    /// Subjects the room phone follows at once.
    public static let maxTracked = 8
    static let maxOutlinePoints = 64
    static let maxNameBytes = 64
    /// Largest payload of an ordinary message.
    static let maxControlPayload = 32 * 1024
    static let mapChunkBytes = 64 * 1024
    /// An ARWorldMap of a flat is usually a few to a few tens of MB. Anything beyond this is refused.
    public static let maxMapBytes = 96 * 1024 * 1024
}

/// Which coordinate system a frame's positions are in.
public enum SpatialFrame: Equatable, Sendable, Hashable {
    /// The room phone's own origin. `epoch` changes whenever that origin is lost.
    case local(epoch: UUID)
    /// The viewer's world: the room phone relocalised to the map with this id.
    case shared(mapID: UUID)
}

/// A subject plus what the drawing side needs but `TrackedSubject` has no field for.
public struct PlacedSubject: Equatable, Sendable, Identifiable {
    public var id: UUID { tracked.id }
    public var tracked: TrackedSubject
    /// Measured width of the subject's box in metres, nil if not measured. Outline x is normalised to it.
    public var width: Float?
    /// Horizontal speed in metres per second. 0: no movement beyond the jitter of the measurement. nil: cannot be told.
    /// Decided once, by `MovementTest` on the room phone.
    public var speed: Float?
    public init(tracked: TrackedSubject, width: Float?, speed: Float?) { self.tracked = tracked; self.width = width; self.speed = speed }

    /// The answer for every screen and every sensor reading.
    public var movement: Movement { speed.map { $0 > 0 ? .moving : .still } ?? .unknown }

    /// The seen part of the body in metres: x to the camera's right, y above the floor. nil when it was not outlined
    /// or not all of its measures are known; then only a plain marker may be drawn.
    public var figure: [SIMD2<Float>]? {
        let t = tracked, extent = t.outlineTop - t.outlineBottom
        guard t.outline.count >= 3, let width, width > 0, t.height > 0, extent > 0 else { return nil }
        return t.outline.map { SIMD2($0.x * width, t.outlineBottom + $0.y * extent) }
    }
}

/// Seen by the camera, but its place in the room could not be measured.
public struct UnplacedSubject: Equatable, Sendable {
    public enum Reason: UInt8, Sendable, CaseIterable { case noFloor = 1, feetHidden, tooFar, notTracking }
    public var subject: Subject
    public var reason: Reason
    public init(subject: Subject, reason: Reason) { self.subject = subject; self.reason = reason }
}

public struct SubjectFrame: Equatable, Sendable {
    public var sequence: UInt32
    /// Capture time on the room phone's clock, seconds since reference date.
    public var time: TimeInterval
    public var space: SpatialFrame
    public var cameraPosition: SIMD3<Float>
    /// Unit vector on the floor plane, where the camera looks.
    public var cameraHeading: SIMD2<Float>
    public var subjects: [PlacedSubject]
    public var unplaced: [UnplacedSubject]
    public init(sequence: UInt32, time: TimeInterval, space: SpatialFrame, cameraPosition: SIMD3<Float>,
                cameraHeading: SIMD2<Float>, subjects: [PlacedSubject], unplaced: [UnplacedSubject]) {
        self.sequence = sequence; self.time = time; self.space = space; self.cameraPosition = cameraPosition
        self.cameraHeading = cameraHeading; self.subjects = subjects; self.unplaced = unplaced
    }
}

public struct NodeStatus: Equatable, Sendable {
    public enum Camera: UInt8, Sendable, CaseIterable { case starting = 1, running, interrupted, tooHot, denied, unsupported, failed }
    public enum Light: UInt8, Sendable, CaseIterable { case ok = 1, dim, dark }
    public enum Heat: UInt8, Sendable, CaseIterable { case normal = 1, warm, hot, critical }
    public enum Position: UInt8, Sendable, CaseIterable {
        /// Tracking is not ready; hold the phone and show it the room.
        case searching = 1
        case local
        /// A map arrived, the phone has not recognised the room yet.
        case relocalising
        case shared
    }
    public enum Floor: UInt8, Sendable, CaseIterable {
        case missing = 1
        /// Lowest surface seen, not confirmed as floor by ARKit.
        case guessed
        case found
    }
    public var camera: Camera
    public var light: Light
    public var heat: Heat
    public var position: Position
    public var floor: Floor
    public var hasLiDAR: Bool
    /// Images analysed per second, measured.
    public var analysisRate: Float
    public init(camera: Camera = .starting, light: Light = .ok, heat: Heat = .normal, position: Position = .searching,
                floor: Floor = .missing, hasLiDAR: Bool = false, analysisRate: Float = 0) {
        self.camera = camera; self.light = light; self.heat = heat; self.position = position
        self.floor = floor; self.hasLiDAR = hasLiDAR; self.analysisRate = analysisRate
    }
}

public struct Hello: Equatable, Sendable {
    public enum Role: UInt8, Sendable, CaseIterable { case node = 1, viewer }
    public var version: UInt16
    public var role: Role
    public var deviceID: UUID
    public var name: String
    public init(version: UInt16 = LinkProtocol.version, role: Role, deviceID: UUID, name: String) {
        self.version = version; self.role = role; self.deviceID = deviceID; self.name = name
    }
}

public enum GoodbyeReason: UInt8, Sendable, CaseIterable, Error { case stopped = 1, busy, versionMismatch, protocolError, replaced }
public enum MapOutcome: UInt8, Sendable, CaseIterable { case accepted = 1, corrupted, unreadable, tooLarge }

public struct MapOffer: Equatable, Sendable {
    public var id: UUID
    public var byteCount: UInt32
    /// SHA-256 of the whole map.
    public var digest: Data
    public init(id: UUID, byteCount: UInt32, digest: Data) { self.id = id; self.byteCount = byteCount; self.digest = digest }
}

public enum LinkMessage: Equatable, Sendable {
    case hello(Hello)
    case goodbye(GoodbyeReason)
    case ping(sequence: UInt32, sent: TimeInterval)
    case pong(sequence: UInt32, pingSent: TimeInterval, received: TimeInterval, sent: TimeInterval)
    case frame(SubjectFrame)
    case status(NodeStatus)
    case mapOffer(MapOffer)
    case mapChunk(id: UUID, index: UInt32, data: Data)
    case mapProgress(id: UUID, receivedBytes: UInt32)
    case mapResult(id: UUID, outcome: MapOutcome)
    /// Viewer asks the person holding the room phone to mark the shared floor points.
    case requestFloorPoints
    /// Floor points marked on the room phone, in marking order. Empty: earlier ones are void.
    case floorPoints(epoch: UUID, points: [SIMD3<Float>])
}
