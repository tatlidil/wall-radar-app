import Foundation
import simd
import RadarKit

/// Live readings of other modules, laid over the scan. Holds only what was given to it, and forgets it in time.
public struct LiveLayer: Sendable {
    /// Subjects disappear completely after this many seconds without a new position.
    public static let subjectLife: TimeInterval = 1.5
    /// Room tint: full until 3 s, gone at 6 s. Radio values arrive irregularly.
    public static let tintHold: TimeInterval = 3
    public static let tintLife: TimeInterval = 6

    public struct Tint: Sendable, Equatable, Identifiable {
        public var roomID: UUID
        /// 0...1, already faded by age.
        public var strength: Double
        public var sources: [SensorKind]
        public var age: TimeInterval
        public var id: UUID { roomID }
    }
    public struct Seen: Sendable, Equatable, Identifiable {
        public var subject: TrackedSubject
        /// Measured width of the subject's box in metres. Without it the outline has no known proportions.
        public var width: Float? = nil
        /// Where it was seen from. An outline taken from the other side is mirrored for the viewer.
        public var camera: SIMD3<Float>? = nil
        public var opacity: Float
        public var id: UUID { subject.id }
    }

    private struct Key: Hashable { var room: UUID; var source: SensorKind }
    private var motion: [Key: (level: Double, time: TimeInterval)] = [:]
    private var subjects: [TrackedSubject] = []
    /// Measured box widths in metres, by subject.
    public var widths: [UUID: Float] = [:]
    /// Position of the camera that took the outlines.
    public var camera: SIMD3<Float>?
    public init() {}

    /// `now` is this phone's clock; a value stamped in the future counts as arriving now, so it still ages.
    public mutating func setMotion(room: UUID, level: Double, source: SensorKind, time: TimeInterval, now: TimeInterval) {
        guard level.isFinite, time.isFinite, source != .xray else { return }
        let key = Key(room: room, source: source), t = min(time, now)
        if let old = motion[key], old.time > t { return }
        motion[key] = (min(max(level, 0), 1), t)
    }

    /// Replaces the whole list: the camera reports everyone it sees at once.
    public mutating func setSubjects(_ list: [TrackedSubject], now: TimeInterval) {
        subjects = list.filter {
            $0.time.isFinite && $0.height.isFinite && $0.position.x.isFinite && $0.position.y.isFinite && $0.position.z.isFinite
        }.map { var s = $0; s.time = min(s.time, now); return s }
    }
    public mutating func clear() { motion = [:]; subjects = [] }

    /// Rooms with motion above the sensor's own threshold (0.5 by contract). A quiet room gets no tint at all:
    /// quiet is not the same as empty.
    public func tints(at now: TimeInterval) -> [Tint] {
        var out: [UUID: Tint] = [:]
        for (k, v) in motion where v.level >= 0.5 {
            let age = max(0, now - v.time)
            guard age < Self.tintLife else { continue }
            let fade = age <= Self.tintHold ? 1 : 1 - (age - Self.tintHold) / (Self.tintLife - Self.tintHold)
            let s = (0.4 + 0.6 * (v.level - 0.5) / 0.5) * fade
            var t = out[k.room] ?? Tint(roomID: k.room, strength: 0, sources: [], age: .infinity)
            t.strength = max(t.strength, s); t.age = min(t.age, age); t.sources.append(k.source)
            out[k.room] = t
        }
        return out.values.map { var t = $0; t.sources.sort { $0.rawValue < $1.rawValue }; return t }
            .sorted { $0.roomID.uuidString < $1.roomID.uuidString }
    }

    /// Full for half a second, then fading to nothing at 1.5 s.
    public func seen(at now: TimeInterval) -> [Seen] {
        subjects.compactMap { s in
            let age = max(0, now - s.time)
            guard age < Self.subjectLife else { return nil }
            return Seen(subject: s, width: widths[s.id], camera: camera, opacity: Float(min(1, (Self.subjectLife - age) / (Self.subjectLife - 0.5))))
        }
    }
    public func isEmpty(at now: TimeInterval) -> Bool { tints(at: now).isEmpty && seen(at: now).isEmpty }
}

/// A measured outline as a flat shape in the world, turned to the viewer around the vertical axis. It stands between
/// the heights it was seen at: what a sofa hid from the camera stays open.
public struct Silhouette: Sendable {
    public var points: [SIMD3<Float>]
    public var triangles: [SIMD3<UInt32>]

    /// nil when there is no usable outline; the caller then draws a plain marker.
    /// The outline is normalised to the subject's box, so both box sides must have been measured. A missing width is
    /// not guessed: a stretched body would be an invented one.
    public static func make(_ s: TrackedSubject, width: Float?, eye: SIMD3<Float>, seenFrom camera: SIMD3<Float>? = nil) -> Silhouette? {
        let low = s.outlineBottom, extent = s.outlineTop - s.outlineBottom
        guard low.isFinite, low > -0.3, extent.isFinite, extent > 0.03, s.outlineTop < 2.8 else { return nil }
        guard let width, width.isFinite, width > 0.03, width < 2.5, s.outline.count >= 3, s.height > 0.05, s.height < 2.5,
              s.outline.allSatisfy({ $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 0.6 && $0.y > -0.2 && $0.y < 1.2 }) else { return nil }
        let ring = Polyline.simplifyRing(s.outline, tolerance: 0.004)
        guard let tri = Polyline.triangulate(ring) else { return nil }
        var to = SIMD3(eye.x - s.position.x, 0, eye.z - s.position.z)
        to = simd_length(to) > 1e-3 ? simd_normalize(to) : SIMD3(0, 0, 1)
        let right = SIMD3(to.z, 0, -to.x)
        var w = width
        if let camera {
            // Outline x runs to the camera's right. Seen from behind the subject, that is the viewer's left.
            let c = SIMD3(camera.x - s.position.x, 0, camera.z - s.position.z)
            if simd_dot(SIMD3(c.z, 0, -c.x), right) < 0 { w = -w }
        }
        return Silhouette(points: ring.map { s.position + right * ($0.x * w) + SIMD3(0, low + min(max($0.y, 0), 1) * extent, 0) }, triangles: tri)
    }
}
