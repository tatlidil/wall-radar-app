import Foundation
import simd
import RadarKit

/// Builds a mesh the way the LiDAR would see it: only surfaces facing the inside of rooms, jittered, in small triangles.
/// Used by the tests and by the clearly labelled sample home on the simulator.
public struct SyntheticHome {
    public private(set) var mesh = ScanMesh()
    public var step: Float
    public var noise: Float
    private var rng: UInt64
    public static let floorY: Float = -1.3

    public init(step: Float = 0.09, noise: Float = 0.008, seed: UInt64 = 7) { self.step = step; self.noise = noise; rng = seed }

    private mutating func jitter() -> Float {
        // xorshift; sum of three uniforms is close enough to a bell curve.
        var s: Float = 0
        for _ in 0..<3 { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; s += Float(rng % 10_000) / 10_000 - 0.5 }
        return s * 2 * noise
    }

    /// Rectangle spanned by u and v from `o`; the scanned side is cross(u, v). `holes` in metres along u and v.
    public mutating func quad(_ o: SIMD3<Float>, _ u: SIMD3<Float>, _ v: SIMD3<Float>, _ cls: SurfaceClass,
                              holes: [(u: ClosedRange<Float>, v: ClosedRange<Float>)] = []) {
        let lu = simd_length(u), lv = simd_length(v)
        guard lu > 0, lv > 0 else { return }
        let nu = max(1, Int((lu / step).rounded())), nv = max(1, Int((lv / step).rounded()))
        let n = simd_normalize(simd_cross(u, v)), base = UInt32(mesh.positions.count)
        for j in 0...nv { for i in 0...nu {
            mesh.positions.append(o + u * (Float(i) / Float(nu)) + v * (Float(j) / Float(nv)) + n * jitter())
        } }
        for j in 0..<nv { for i in 0..<nu {
            let cu = (Float(i) + 0.5) / Float(nu) * lu, cv = (Float(j) + 0.5) / Float(nv) * lv
            if holes.contains(where: { $0.u.contains(cu) && $0.v.contains(cv) }) { continue }
            let a = base + UInt32(j * (nu + 1) + i), b = a + 1, c = a + UInt32(nu + 1), d = c + 1
            mesh.faces.append(SIMD3(a, b, d)); mesh.faces.append(SIMD3(a, d, c))
            mesh.classes.append(cls); mesh.classes.append(cls)
        } }
    }

    public struct Door { public var wall: Int; public var from: Float; public var to: Float
        /// `wall`: 0 = z min, 1 = x max, 2 = z max, 3 = x min. `from`, `to`: world x or z.
        public init(wall: Int, from: Float, to: Float) { self.wall = wall; self.from = from; self.to = to } }

    /// Inside faces of a rectangular room.
    public mutating func room(x: ClosedRange<Float>, z: ClosedRange<Float>, height h: Float = 2.6, doors: [Door] = [],
                              wallClass: SurfaceClass = .wall) {
        let y = Self.floorY, x0 = x.lowerBound, x1 = x.upperBound, z0 = z.lowerBound, z1 = z.upperBound
        quad(SIMD3(x0, y, z0), SIMD3(0, 0, z1 - z0), SIMD3(x1 - x0, 0, 0), .floor)
        quad(SIMD3(x0, y + h, z0), SIMD3(x1 - x0, 0, 0), SIMD3(0, 0, z1 - z0), .ceiling)
        func holes(_ w: Int, _ flip: (Float) -> Float) -> [(u: ClosedRange<Float>, v: ClosedRange<Float>)] {
            doors.filter { $0.wall == w }.map { d in
                let a = flip(d.from), b = flip(d.to)
                return (min(a, b)...max(a, b), 0...2.05)
            }
        }
        let up = SIMD3<Float>(0, h, 0)
        quad(SIMD3(x0, y, z0), SIMD3(x1 - x0, 0, 0), up, wallClass, holes: holes(0) { $0 - x0 })
        quad(SIMD3(x1, y, z0), SIMD3(0, 0, z1 - z0), up, wallClass, holes: holes(1) { $0 - z0 })
        quad(SIMD3(x1, y, z1), SIMD3(x0 - x1, 0, 0), up, wallClass, holes: holes(2) { x1 - $0 })
        quad(SIMD3(x0, y, z1), SIMD3(0, 0, z0 - z1), up, wallClass, holes: holes(3) { z1 - $0 })
    }

    /// Four sides and the top of a piece of furniture.
    public mutating func block(x: ClosedRange<Float>, z: ClosedRange<Float>, bottom: Float = 0, top: Float, _ cls: SurfaceClass) {
        let y = Self.floorY + bottom, h = SIMD3<Float>(0, top - bottom, 0)
        let x0 = x.lowerBound, x1 = x.upperBound, z0 = z.lowerBound, z1 = z.upperBound
        quad(SIMD3(x1, y, z0), SIMD3(x0 - x1, 0, 0), h, cls)
        quad(SIMD3(x1, y, z1), SIMD3(0, 0, z0 - z1), h, cls)
        quad(SIMD3(x0, y, z1), SIMD3(x1 - x0, 0, 0), h, cls)
        quad(SIMD3(x0, y, z0), SIMD3(0, 0, z1 - z0), h, cls)
        quad(SIMD3(x0, y + top - bottom, z0), SIMD3(0, 0, z1 - z0), SIMD3(x1 - x0, 0, 0), cls)
    }

    /// Floor strip through an open doorway.
    public mutating func sill(x: ClosedRange<Float>, z: ClosedRange<Float>) {
        quad(SIMD3(x.lowerBound, Self.floorY, z.lowerBound), SIMD3(0, 0, z.upperBound - z.lowerBound),
             SIMD3(x.upperBound - x.lowerBound, 0, 0), .floor)
    }

    // MARK: Sample flat

    public static let salonID = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!
    public static let bedroomID = UUID(uuidString: "00000000-0000-4000-8000-0000000000A2")!
    public static let hallID = UUID(uuidString: "00000000-0000-4000-8000-0000000000A3")!

    /// Living room and bedroom share a closed wall (x 4.5 to 4.62); both open to a hall.
    public static func flat(noise: Float = 0.008, step: Float = 0.09, seed: UInt64 = 7) -> SyntheticHome {
        var h = SyntheticHome(step: step, noise: noise, seed: seed)
        h.room(x: 0...4.5, z: 0...4, doors: [Door(wall: 2, from: 3.2, to: 4.1)])
        h.room(x: 4.62...8.1, z: 0...4, doors: [Door(wall: 2, from: 5.0, to: 5.9)])
        h.room(x: 0...8.1, z: 4.12...5.4, doors: [Door(wall: 0, from: 3.2, to: 4.1), Door(wall: 0, from: 5.0, to: 5.9)])
        h.sill(x: 3.2...4.1, z: 4...4.12)
        h.sill(x: 5.0...5.9, z: 4...4.12)
        h.block(x: 0.1...1.0, z: 0.8...3.0, top: 0.45, .seat)          // sofa
        h.block(x: 1.6...2.5, z: 1.5...2.3, top: 0.4, .table)          // coffee table
        h.block(x: 6.0...7.9, z: 0.1...1.7, top: 0.5, .none)           // bed
        h.block(x: 7.5...8.05, z: 2.2...3.7, top: 2.1, .none)          // wardrobe
        h.block(x: 5.3...5.8, z: 0.1...0.5, top: 0.55, .table)         // night table
        return h
    }

    public static func sampleScan(at time: TimeInterval) -> RoomScan {
        let m = MeshReducer.reduce([flat().mesh], voxel: 0.06, maxFaces: 300_000)
        let y: Float = 0.1
        return RoomScan(scannedAt: time, mesh: m.mesh, voxel: m.voxel, rooms: [
            MappedRoom(room: Room(id: salonID, name: L("Salon", "Living room")), marks: [SIMD3(2.8, y, 2.8)]),
            MappedRoom(room: Room(id: bedroomID, name: L("Yatak odası", "Bedroom")), marks: [SIMD3(6, y, 2.7)]),
            MappedRoom(room: Room(id: hallID, name: L("Koridor", "Hallway")), marks: [SIMD3(4.5, y, 4.8)]),
        ], light: 900, simulated: true)
    }
}
