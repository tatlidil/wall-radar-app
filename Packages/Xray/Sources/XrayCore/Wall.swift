import Foundation
import simd
import RadarKit

/// The wall the phone points at, taken from the scan.
public struct WallHit: Sendable, Equatable {
    /// Aimed point on the wall, x and z.
    public var point: SIMD2<Float>
    /// Unit normal towards the viewer.
    public var normal: SIMD2<Float>
    /// Metres from the phone along the viewing direction, on the floor plane.
    public var distance: Float
    public var line: Int
    public init(point: SIMD2<Float>, normal: SIMD2<Float>, distance: Float, line: Int) {
        self.point = point; self.normal = normal; self.distance = distance; self.line = line
    }
}

public enum WallFinder {
    public static let maxDistance: Float = 6

    /// First wall along the ray. Tall furniture standing in front of a wall is looked through.
    public static func find(_ plan: HousePlan, from o: SIMD2<Float>, towards dir: SIMD2<Float>) -> WallHit? {
        let len = simd_length(dir)
        // Looking at the floor or the ceiling: there is no wall in front.
        guard len > 0.35 else { return nil }
        let d = dir / len
        var hits: [(t: Float, i: Int)] = []
        for (i, l) in plan.lines.enumerated() where l.support >= 2 || l.kind != .object {
            let e = l.b - l.a
            let det = d.x * e.y - d.y * e.x
            guard abs(det) > 1e-6 else { continue }
            let q = l.a - o
            let t = (q.x * e.y - q.y * e.x) / det
            let s = (q.x * d.y - q.y * d.x) / det
            // Lines end a little before a corner because of the mesh grid; 8 cm closes that slit.
            let slack = 0.08 / max(l.length, 0.1)
            guard t > 0.05, t < maxDistance, s > -slack, s < 1 + slack else { continue }
            hits.append((t, i))
        }
        hits.sort { $0.t < $1.t }
        guard var hit = hits.first else { return nil }
        if plan.lines[hit.i].kind == .object {
            // Nothing wall-like within a metre: the object itself is all that is known to stand there.
            hit = hits.first { plan.lines[$0.i].kind != .object && $0.t - hit.t < 1 } ?? hit
        }
        var n = plan.lines[hit.i].normal
        if simd_dot(n, d) > 0 { n = -n }
        // Grazing view: the window would be a sliver.
        guard simd_dot(n, d) < -0.35 else { return nil }
        return WallHit(point: o + d * hit.t, normal: n, distance: hit.t, line: hit.i)
    }

    public struct Behind: Sendable, Equatable {
        /// Share of the sampled area behind the wall that was scanned, 0...1.
        public var covered: Float
        /// Marked room that fills most of it.
        public var roomID: UUID?
    }

    /// What the scan knows behind the wall in viewing direction.
    public static func behind(_ plan: HousePlan, _ hit: WallHit, towards dir: SIMD2<Float>) -> Behind {
        let d = simd_normalize(dir), side = SIMD2(-d.y, d.x)
        var covered = 0, total = 0
        var votes: [Int: Int] = [:]
        for depth in stride(from: Float(0.4), through: 2.4, by: 0.2) {
            for s in [Float(-0.4), 0, 0.4] {
                let p = hit.point + d * depth + side * (s * depth)
                total += 1
                if plan.grid.isCovered(p) { covered += 1 }
                if let r = plan.grid.roomIndex(p) { votes[r, default: 0] += 1 }
            }
        }
        let best = votes.max { ($0.value, -$0.key) < ($1.value, -$1.key) }
        return Behind(covered: Float(covered) / Float(total),
                      roomID: best.flatMap { $0.value * 4 > total ? plan.regions[$0.key].id : nil })
    }
}

/// The cut in the wall, in the AR world frame.
public struct WallWindow: Sendable, Equatable {
    public var centre: SIMD3<Float>
    /// Horizontal unit normal towards the viewer.
    public var normal: SIMD3<Float>
    public var half: SIMD2<Float>
    public var right: SIMD3<Float> { SIMD3(normal.z, 0, -normal.x) }
    /// Plane n·p + d that is positive behind the wall.
    public var behindPlane: SIMD4<Float> {
        SIMD4(-normal.x, 0, -normal.z, simd_dot(normal, centre))
    }

    /// Fills about 80 % of the view, so a rim of the real wall always stays visible around it.
    public static func fitted(hit: WallHit, aim: SIMD3<Float>, eye: SIMD3<Float>, tanHalfFov: SIMD2<Float>,
                              floorY: Float, ceilingY: Float?) -> WallWindow {
        let reach = max(hit.distance, 0.4)
        let half = simd_clamp(tanHalfFov * reach * 0.8, SIMD2(0.22, 0.3), SIMD2(1.6, 1.25))
        // Height where the central ray meets the wall.
        let flat = max(simd_length(SIMD2(aim.x, aim.z)), 1e-3)
        var y = eye.y + aim.y / flat * hit.distance
        let lo = floorY + 0.02 + half.y, hi = (ceilingY ?? floorY + 2.4) - 0.02 - half.y
        y = lo < hi ? min(max(y, lo), hi) : (lo + hi) / 2
        return WallWindow(centre: SIMD3(hit.point.x, y, hit.point.y), normal: SIMD3(hit.normal.x, 0, hit.normal.y), half: half)
    }
}

/// Keeps the window calm: it glides along one wall, and changes to another wall only after that wall was aimed at
/// for a moment.
public struct WindowTracker: Sendable {
    public private(set) var window: WallWindow?
    /// 0 closed, 1 open.
    public private(set) var openness: Float = 0
    private var last: TimeInterval?
    private var otherSince: TimeInterval?
    private var missingSince: TimeInterval?
    public init() {}

    public mutating func update(_ target: WallWindow?, at t: TimeInterval) {
        let dt = Float(min(max(t - (last ?? t), 0), 0.2))
        last = t
        guard let target else {
            otherSince = nil
            if missingSince == nil { missingSince = t }
            // A blink of the wall finder does not close it.
            if t - missingSince! > 0.25 {
                openness = max(0, openness - dt * 5)
                if openness == 0 { window = nil }
            }
            return
        }
        missingSince = nil
        guard var w = window else {
            window = target; openness = min(1, dt * 4); return
        }
        let samePlane = simd_dot(w.normal, target.normal) > 0.97 && abs(simd_dot(target.centre - w.centre, w.normal)) < 0.15
        if samePlane {
            otherSince = nil
            let k = 1 - exp(-dt / 0.12)
            w.centre += (target.centre - w.centre) * k
            w.normal = simd_normalize(w.normal + (target.normal - w.normal) * k)
            w.half += (target.half - w.half) * k
            window = w
            openness = min(1, openness + dt * 4)
        } else {
            if otherSince == nil { otherSince = t }
            if t - otherSince! > 0.2 { window = target; openness = 0.2; otherSince = nil }
        }
    }
    public mutating func reset() { self = WindowTracker() }
}

/// Compares the live LiDAR distance with the scanned wall. When the phone keeps measuring clearly farther than the
/// wall it believes to face, scan and reality do not match.
public struct AlignmentCheck: Sendable {
    public private(set) var mismatch = false
    private var score: Float = 0
    public init() {}
    /// `live` and `expected`: metres from the phone to the surface in the centre of the view.
    public mutating func add(live: Float?, expected: Float?) {
        guard let live, let expected, live.isFinite, live > 0.1, expected < 4.5 else { return }
        // Nearer is normal: someone or something stands in between. Farther means the wall is not where the scan says.
        score = min(max(score + (live > expected + max(0.35, expected * 0.12) ? 1 : -1.5), 0), 30)
        if score >= 20 { mismatch = true } else if score == 0 { mismatch = false }
    }
    public mutating func reset() { self = AlignmentCheck() }
}
