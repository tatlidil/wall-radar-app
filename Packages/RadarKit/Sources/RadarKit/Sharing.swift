import Foundation
import Combine
import simd

// Optional contracts between modules. The shell looks for them with `as?`, so an engine that does not adopt one
// still builds and runs; the matching piece of the home screen then says that there is no data.

/// A room outline seen from above, in the scan's own frame (metres).
public struct PlanRoom: Codable, Sendable, Identifiable, Equatable {
    public var room: Room
    /// Floor polygon, x and z of the AR world frame. Empty when the scan only knows a point inside the room.
    public var outline: [SIMD2<Float>]
    /// A point the user marked inside the room.
    public var mark: SIMD2<Float>?
    public var id: UUID { room.id }
    public init(room: Room, outline: [SIMD2<Float>], mark: SIMD2<Float>? = nil) {
        self.room = room; self.outline = outline; self.mark = mark
    }

    /// Where the name goes.
    public var centre: SIMD2<Float> {
        if let mark { return mark }
        guard !outline.isEmpty else { return .zero }
        // Area centroid; falls back to the mean for degenerate outlines.
        var area: Float = 0, c = SIMD2<Float>.zero
        for i in outline.indices {
            let a = outline[i], b = outline[(i + 1) % outline.count]
            let cross = a.x * b.y - b.x * a.y
            area += cross; c += (a + b) * cross
        }
        guard abs(area) > 1e-4 else { return outline.reduce(.zero, +) / Float(outline.count) }
        return c / (3 * area)
    }

    public func contains(_ p: SIMD2<Float>) -> Bool {
        var inside = false
        var j = outline.count - 1
        for i in outline.indices {
            let a = outline[i], b = outline[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }
}

/// A piece of scanned wall seen from above.
public struct PlanWall: Codable, Sendable, Equatable {
    public var a: SIMD2<Float>
    public var b: SIMD2<Float>
    public init(a: SIMD2<Float>, b: SIMD2<Float>) { self.a = a; self.b = b }
}

/// Floor plan measured by a LiDAR scan. Geometry only: it never says who is inside.
public struct FloorPlan: Codable, Sendable, Equatable {
    public var rooms: [PlanRoom]
    /// Wall pieces, for scans that know the walls but not closed room outlines.
    public var walls: [PlanWall]
    /// Seconds since reference date.
    public var scannedAt: TimeInterval
    /// True only for the drawn plan of demo mode.
    public var simulated: Bool
    public init(rooms: [PlanRoom], walls: [PlanWall] = [], scannedAt: TimeInterval, simulated: Bool = false) {
        self.rooms = rooms; self.walls = walls; self.scannedAt = scannedAt; self.simulated = simulated
    }
    public func room(at p: SIMD2<Float>) -> Room? { rooms.first { $0.contains(p) }?.room }

    private var points: [SIMD2<Float>] { rooms.flatMap { $0.outline + [$0.centre] } + walls.flatMap { [$0.a, $0.b] } }
    public var isEmpty: Bool { points.isEmpty }

    /// Rotation in radians that lines the walls up with the screen: an AR scan starts at any heading.
    /// Smallest bounding box over whole degrees, then turned so the long side runs across.
    public func screenRotation() -> Float {
        let p = points
        guard p.count > 1 else { return 0 }
        func box(_ a: Float) -> SIMD2<Float> {
            let q = p.map { Self.rotate($0, a) }
            return q.reduce(q[0], simd_max) - q.reduce(q[0], simd_min)
        }
        let best = (0..<90).map { Float($0) * .pi / 180 }.min { a, b in
            let x = box(a), y = box(b); return x.x * x.y < y.x * y.y - 1e-4
        } ?? 0
        let size = box(best)
        return size.y > size.x ? best + .pi / 2 : best
    }
    /// Lower and upper corner after the rotation.
    public func bounds(rotatedBy angle: Float) -> (min: SIMD2<Float>, max: SIMD2<Float>) {
        let q = points.map { Self.rotate($0, angle) }
        guard let first = q.first else { return (.zero, .zero) }
        return (q.reduce(first, simd_min), q.reduce(first, simd_max))
    }
    public static func rotate(_ p: SIMD2<Float>, _ a: Float) -> SIMD2<Float> {
        SIMD2(p.x * cos(a) - p.y * sin(a), p.x * sin(a) + p.y * cos(a))
    }
}

/// The Xray engine adopts this. The value is nil until a scan exists.
@MainActor public protocol FloorPlanSource: AnyObject {
    var floorPlan: AnyPublisher<FloorPlan?, Never> { get }
}

/// The Link engine adopts this. An empty array means "the camera sees nobody right now", not "the home is empty".
@MainActor public protocol SubjectSource: AnyObject {
    var trackedSubjects: AnyPublisher<[TrackedSubject], Never> { get }
}

/// The Xray engine adopts this to draw what a camera node located. The shell connects source and sink.
@MainActor public protocol SubjectSink: AnyObject {
    func show(_ subjects: [TrackedSubject])
}

/// An engine that adopts this can fill its own screen with simulated values in demo mode. While on, it must not
/// touch any hardware and every Evidence it sends must have `simulated = true`. Engines without it get a plain
/// demo view from the shell instead of their own screen.
@MainActor public protocol DemoCapable: AnyObject {
    func setDemo(_ on: Bool)
}
