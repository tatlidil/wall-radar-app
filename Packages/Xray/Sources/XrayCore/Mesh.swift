import Foundation
import simd

/// Same raw order as ARMeshClassification.
public enum SurfaceClass: UInt8, Codable, Sendable, CaseIterable {
    case none, wall, floor, ceiling, table, seat, window, door
}

public struct Box: Equatable, Sendable {
    public var min: SIMD3<Float>
    public var max: SIMD3<Float>
    public init(min: SIMD3<Float>, max: SIMD3<Float>) { self.min = min; self.max = max }
    public static let empty = Box(min: SIMD3(repeating: .infinity), max: SIMD3(repeating: -.infinity))
    public var isEmpty: Bool { !(min.x <= max.x) }
    public mutating func add(_ p: SIMD3<Float>) { min = simd_min(min, p); max = simd_max(max, p) }
    public mutating func add(_ b: Box) { min = simd_min(min, b.min); max = simd_max(max, b.max) }
}

/// Indexed triangles in the AR world frame (metres, y up). Counter-clockwise seen from the scanned side.
public struct ScanMesh: Sendable, Equatable {
    public var positions: [SIMD3<Float>] = []
    public var faces: [SIMD3<UInt32>] = []
    /// One per face.
    public var classes: [SurfaceClass] = []
    public init() {}
    public init(positions: [SIMD3<Float>], faces: [SIMD3<UInt32>], classes: [SurfaceClass]) {
        self.positions = positions; self.faces = faces; self.classes = classes
    }

    @inline(__always) public func corners(_ f: Int) -> (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) {
        let t = faces[f]
        return (positions[Int(t.x)], positions[Int(t.y)], positions[Int(t.z)])
    }
    /// Length is twice the area.
    @inline(__always) public func areaNormal(_ f: Int) -> SIMD3<Float> {
        let (a, b, c) = corners(f)
        return simd_cross(b - a, c - a)
    }
    public var bounds: Box {
        var b = Box.empty
        for p in positions { b.add(p) }
        return b
    }
    public mutating func append(_ m: ScanMesh) {
        let base = UInt32(positions.count)
        positions += m.positions
        faces += m.faces.map { $0 &+ SIMD3(repeating: base) }
        classes += m.classes
    }
}

/// Vertex clustering on a grid that is fixed in the world, so neighbouring AR mesh anchors fall on the same
/// clusters and their seams close. Averaging inside a cell also takes the edge off LiDAR noise.
public struct MeshReducer {
    public let voxel: Float
    private var cluster: [Int64: UInt32] = [:]
    private var sum: [SIMD3<Float>] = []
    private var weight: [Float] = []
    private var faceIndex: [SIMD3<UInt32>: Int] = [:]
    private var faces: [SIMD3<UInt32>] = []
    private var classes: [SurfaceClass] = []

    public init(voxel: Float) { self.voxel = Swift.max(voxel, 0.03) }

    public var faceCount: Int { faces.count }

    public mutating func add(_ mesh: ScanMesh) {
        var map = [UInt32](repeating: .max, count: mesh.positions.count)
        for (i, p) in mesh.positions.enumerated() where p.x.isFinite && p.y.isFinite && p.z.isFinite {
            let c = (p / voxel).rounded(.down)
            // 21 bits per axis: about 60 km at 6 cm. Anything outside is a broken vertex.
            guard simd_reduce_max(simd_abs(c)) < 1_000_000 else { continue }
            let key = (Int64(c.x) + 1_048_576) << 42 | (Int64(c.y) + 1_048_576) << 21 | (Int64(c.z) + 1_048_576)
            if let k = cluster[key] {
                sum[Int(k)] += p; weight[Int(k)] += 1; map[i] = k
            } else {
                let k = UInt32(sum.count)
                cluster[key] = k; sum.append(p); weight.append(1); map[i] = k
            }
        }
        for (f, t) in mesh.faces.enumerated() {
            guard Int(t.x) < map.count, Int(t.y) < map.count, Int(t.z) < map.count else { continue }
            let a = map[Int(t.x)], b = map[Int(t.y)], c = map[Int(t.z)]
            guard a != .max, b != .max, c != .max, a != b, b != c, a != c else { continue }
            // Rotate so the smallest index leads; winding is kept, so both sides of a thin panel survive.
            let k = a < b && a < c ? SIMD3(a, b, c) : (b < c ? SIMD3(b, c, a) : SIMD3(c, a, b))
            let cls = f < mesh.classes.count ? mesh.classes[f] : .none
            if let old = faceIndex[k] {
                if classes[old] == .none { classes[old] = cls }
            } else {
                faceIndex[k] = faces.count; faces.append(k); classes.append(cls)
            }
        }
    }

    /// Drops floating islands smaller than `minIsland` faces (someone walking by, sensor speckle).
    public func finish(minIsland: Int = 12) -> ScanMesh {
        var parent = Array(0..<sum.count)
        func root(_ i: Int) -> Int {
            var r = i
            while parent[r] != r { parent[r] = parent[parent[r]]; r = parent[r] }
            return r
        }
        for t in faces {
            let a = root(Int(t.x)), b = root(Int(t.y)); if a != b { parent[a] = b }
            let c = root(Int(t.z)), d = root(b); if c != d { parent[c] = d }
        }
        var size = [Int](repeating: 0, count: sum.count)
        for t in faces { size[root(Int(t.x))] += 1 }

        var out = ScanMesh()
        var remap = [UInt32](repeating: .max, count: sum.count)
        func vertex(_ i: UInt32) -> UInt32 {
            if remap[Int(i)] == .max {
                remap[Int(i)] = UInt32(out.positions.count)
                out.positions.append(sum[Int(i)] / weight[Int(i)])
            }
            return remap[Int(i)]
        }
        for (f, t) in faces.enumerated() where size[root(Int(t.x))] >= minIsland {
            out.faces.append(SIMD3(vertex(t.x), vertex(t.y), vertex(t.z)))
            out.classes.append(classes[f])
        }
        return out
    }

    /// Reduces to at most `maxFaces` by coarsening the grid step by step.
    public static func reduce(_ pieces: [ScanMesh], voxel: Float, maxFaces: Int) -> (mesh: ScanMesh, voxel: Float) {
        var v = voxel
        while true {
            var r = MeshReducer(voxel: v)
            for p in pieces { r.add(p) }
            let m = r.finish()
            if m.faces.count <= maxFaces || v > 0.25 { return (m, v) }
            v *= 1.25
        }
    }
}

/// View frustum in Metal clip space (z 0...1).
public struct Frustum: Sendable {
    public var planes: [SIMD4<Float>]
    public init(viewProjection m: simd_float4x4) {
        let r = m.transpose
        planes = [r[3] + r[0], r[3] - r[0], r[3] + r[1], r[3] - r[1], r[2], r[3] - r[2]]
    }
    public func intersects(_ b: Box) -> Bool {
        for p in planes {
            let n = SIMD3(p.x, p.y, p.z)
            let far = SIMD3(n.x > 0 ? b.max.x : b.min.x, n.y > 0 ? b.max.y : b.min.y, n.z > 0 ? b.max.z : b.min.z)
            if simd_dot(n, far) + p.w < 0 { return false }
        }
        return true
    }
}

public extension Box {
    /// True when some corner lies on the positive side of the plane n·p + d.
    func reaches(beyond n: SIMD3<Float>, _ d: Float) -> Bool {
        let far = SIMD3(n.x > 0 ? max.x : min.x, n.y > 0 ? max.y : min.y, n.z > 0 ? max.z : min.z)
        return simd_dot(n, far) + d > 0
    }
}
