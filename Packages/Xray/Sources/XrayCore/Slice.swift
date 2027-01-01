import Foundation
import simd

/// Where one triangle crosses an axis-aligned plane. Points carry the mesh edge they sit on, so chaining is exact.
public struct SliceSegment: Sendable {
    public var a: SIMD3<Float>
    public var b: SIMD3<Float>
    /// Unit normal of the triangle, pointing to the scanned side.
    public var normal: SIMD3<Float>
    public var cls: SurfaceClass
    var from: UInt64
    var to: UInt64
}

public enum MeshSlicer {
    @inline(__always) static func edgeKey(_ i: UInt32, _ j: UInt32) -> UInt64 {
        i < j ? UInt64(i) << 32 | UInt64(j) : UInt64(j) << 32 | UInt64(i)
    }

    /// Cuts one triangle at `axis` = `h`. A vertex exactly on the plane counts as above, so nothing is cut twice.
    @inline(__always) static func cut(_ m: ScanMesh, _ f: Int, axis: Int, at h: Float) -> SliceSegment? {
        let t = m.faces[f]
        let ids = (t.x, t.y, t.z)
        let (p0, p1, p2) = m.corners(f)
        let u0 = p0[axis] >= h, u1 = p1[axis] >= h, u2 = p2[axis] >= h
        if u0 == u1 && u1 == u2 { return nil }
        // The corner that is alone on its side.
        let (i, j, k, pi, pj, pk, up) = u1 == u2 ? (ids.0, ids.1, ids.2, p0, p1, p2, u0)
            : u0 == u2 ? (ids.1, ids.2, ids.0, p1, p2, p0, u1) : (ids.2, ids.0, ids.1, p2, p0, p1, u2)
        @inline(__always) func cross(_ s: UInt32, _ ps: SIMD3<Float>, _ e: UInt32, _ pe: SIMD3<Float>) -> SIMD3<Float> {
            // Same operand order for both triangles of an edge gives bit-identical points.
            let (a, b) = s < e ? (ps, pe) : (pe, ps)
            var p = a + (b - a) * ((h - a[axis]) / (b[axis] - a[axis]))
            p[axis] = h
            return p
        }
        let n = simd_cross(p1 - p0, p2 - p0)
        let l = simd_length(n)
        guard l > 1e-9 else { return nil }
        let q1 = cross(i, pi, j, pj), q2 = cross(i, pi, k, pk)
        let e1 = edgeKey(i, j), e2 = edgeKey(i, k)
        // Direction follows the winding, so neighbours chain head to tail.
        return up ? SliceSegment(a: q1, b: q2, normal: n / l, cls: m.classes[f], from: e1, to: e2)
                  : SliceSegment(a: q2, b: q1, normal: n / l, cls: m.classes[f], from: e2, to: e1)
    }

    public static func slice(_ mesh: ScanMesh, axis: Int, at h: Float) -> [SliceSegment] {
        var out: [SliceSegment] = []
        for f in mesh.faces.indices { if let s = cut(mesh, f, axis: axis, at: h) { out.append(s) } }
        return out
    }

    /// Joins segments into polylines (indices into `segments`, in walking order).
    public static func chains(_ segments: [SliceSegment]) -> [[Int]] {
        var start: [UInt64: Int] = [:], hasPrevious = Set<UInt64>()
        for (i, s) in segments.enumerated() { start[s.from] = i; hasPrevious.insert(s.to) }
        var used = [Bool](repeating: false, count: segments.count)
        var out: [[Int]] = []
        func walk(_ first: Int) {
            var line: [Int] = [], i = first
            while !used[i] {
                used[i] = true; line.append(i)
                guard let n = start[segments[i].to] else { break }
                i = n
            }
            if !line.isEmpty { out.append(line) }
        }
        for (i, s) in segments.enumerated() where !hasPrevious.contains(s.from) { walk(i) }
        for i in segments.indices where !used[i] { walk(i) }
        return out
    }
}

public enum Polyline {
    /// Douglas-Peucker. Returns the indices that stay.
    public static func simplify(_ p: [SIMD2<Float>], tolerance: Float) -> [Int] {
        guard p.count > 2 else { return Array(p.indices) }
        var keep = [Bool](repeating: false, count: p.count)
        keep[0] = true; keep[p.count - 1] = true
        var stack = [(0, p.count - 1)]
        while let (s, e) = stack.popLast() {
            guard e - s > 1 else { continue }
            var worst: Float = -1, at = s
            for i in (s + 1)..<e {
                let d = distance(p[i], p[s], p[e])
                if d > worst { worst = d; at = i }
            }
            if worst > tolerance { keep[at] = true; stack.append((s, at)); stack.append((at, e)) }
        }
        return keep.indices.filter { keep[$0] }
    }

    /// Closed ring without a repeated last point.
    public static func simplifyRing(_ p: [SIMD2<Float>], tolerance: Float) -> [SIMD2<Float>] {
        guard p.count > 4 else { return p }
        let far = p.indices.max { simd_distance_squared(p[$0], p[0]) < simd_distance_squared(p[$1], p[0]) }!
        let first = Array(p[0...far]), second = Array(p[far...]) + [p[0]]
        let a = simplify(first, tolerance: tolerance).map { first[$0] }
        let b = simplify(second, tolerance: tolerance).map { second[$0] }
        return Array(a.dropLast() + b.dropLast())
    }

    public static func distance(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        let d = b - a, l = simd_length_squared(d)
        guard l > 1e-12 else { return simd_distance(p, a) }
        return simd_distance(p, a + d * simd_clamp(simd_dot(p - a, d) / l, 0, 1))
    }

    public static func area(_ p: [SIMD2<Float>]) -> Float {
        var s: Float = 0
        for i in p.indices { let a = p[i], b = p[(i + 1) % p.count]; s += a.x * b.y - b.x * a.y }
        return s / 2
    }

    /// Ear clipping. Input order does not matter; a self-crossing outline gives nil instead of a wrong shape.
    public static func triangulate(_ ring: [SIMD2<Float>]) -> [SIMD3<UInt32>]? {
        guard ring.count >= 3 else { return nil }
        guard !crossesItself(ring) else { return nil }
        var idx = Array(ring.indices)
        if area(ring) < 0 { idx.reverse() }
        func cross(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Float {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        var out: [SIMD3<UInt32>] = []
        while idx.count > 3 {
            var clipped = false
            for i in idx.indices {
                let ia = idx[(i + idx.count - 1) % idx.count], ib = idx[i], ic = idx[(i + 1) % idx.count]
                let a = ring[ia], b = ring[ib], c = ring[ic]
                let k = cross(a, b, c)
                if k < 0 { continue }
                if k > 1e-12 {
                    let blocked = idx.contains { j in
                        guard j != ia, j != ib, j != ic else { return false }
                        let p = ring[j]
                        if p == a || p == b || p == c { return false }
                        return cross(a, b, p) >= 0 && cross(b, c, p) >= 0 && cross(c, a, p) >= 0
                    }
                    if blocked { continue }
                    out.append(SIMD3(UInt32(ia), UInt32(ib), UInt32(ic)))
                }
                idx.remove(at: i); clipped = true
                break
            }
            if !clipped { return nil }
        }
        out.append(SIMD3(UInt32(idx[0]), UInt32(idx[1]), UInt32(idx[2])))
        return out
    }

    static func crossesItself(_ p: [SIMD2<Float>]) -> Bool {
        func side(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Float {
            (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
        }
        let n = p.count
        guard n > 3 else { return false }
        for i in 0..<n {
            for j in (i + 2)..<max(n, i + 2) where !(i == 0 && j == n - 1) {
                let a = p[i], b = p[(i + 1) % n], c = p[j], d = p[(j + 1) % n]
                if side(a, b, c) * side(a, b, d) < 0, side(c, d, a) * side(c, d, b) < 0 { return true }
            }
        }
        return false
    }
}

/// One line of the see-through drawing.
public struct ContourLine: Sendable {
    public var a: SIMD3<Float>
    public var b: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var cls: SurfaceClass
}

/// Turns a chunk into level lines: every 15 cm of height on upright surfaces, a 50 cm grid on level ones.
/// Every line lies on scanned surface; where nothing was scanned there is no line.
public enum ContourBuilder {
    public static let heightStep: Float = 0.15
    public static let gridStep: Float = 0.5

    public static func lines(_ mesh: ScanMesh, floorY: Float) -> [ContourLine] {
        var out: [ContourLine] = []
        func sweep(_ f: Int, axis: Int, step: Float, offset: Float) {
            let (a, b, c) = mesh.corners(f)
            let lo = min(a[axis], b[axis], c[axis]), hi = max(a[axis], b[axis], c[axis])
            var k = ((lo - offset) / step).rounded(.up)
            while offset + k * step <= hi {
                if let s = MeshSlicer.cut(mesh, f, axis: axis, at: offset + k * step), simd_distance_squared(s.a, s.b) > 1e-6 {
                    out.append(ContourLine(a: s.a, b: s.b, normal: s.normal, cls: s.cls))
                }
                k += 1
            }
        }
        for f in mesh.faces.indices {
            let n = mesh.areaNormal(f), l = simd_length(n)
            guard l > 1e-9 else { continue }
            let up = n.y / l
            // The ceiling would cover the picture with a second grid and says nothing about the room.
            if mesh.classes[f] == .ceiling || up < -0.7 { continue }
            if up > 0.7 {
                sweep(f, axis: 0, step: gridStep, offset: 0)
                sweep(f, axis: 2, step: gridStep, offset: 0)
            } else {
                // Half a step up, so no level runs along the noisy floor itself.
                sweep(f, axis: 1, step: heightStep, offset: floorY + heightStep / 2)
            }
        }
        return out
    }
}
