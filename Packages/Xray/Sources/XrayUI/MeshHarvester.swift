#if os(iOS)
import ARKit
import Metal
import XrayCore

/// Collects ARKit's mesh anchors while scanning. Keeps only a decimated copy per anchor; ARKit's own buffers are read
/// and let go. All work happens on one background queue.
final class MeshHarvester: @unchecked Sendable {
    static let voxel: Float = 0.06
    static let maxFaces = 320_000

    private let queue = DispatchQueue(label: "xray.harvest", qos: .userInitiated)
    private let device: MTLDevice?
    private let lock = NSLock()
    private var dirty: [UUID: ARMeshAnchor] = [:]
    private var scheduled = false
    // Queue-only.
    private var pieces: [UUID: ScanMesh] = [:]
    private var wires: [UUID: WirePiece] = [:]
    private var buildsWires = true

    /// On the harvest queue: what to draw, and the number of faces so far.
    var onChange: (([WirePiece], Int) -> Void)?

    init(device: MTLDevice?) { self.device = device }

    func update(_ anchors: [ARAnchor]) {
        let mesh = anchors.compactMap { $0 as? ARMeshAnchor }
        guard !mesh.isEmpty else { return }
        lock.lock()
        for a in mesh { dirty[a.identifier] = a }
        let go = !scheduled
        scheduled = true
        lock.unlock()
        // ARKit updates an anchor many times a second; the newest version every half second is enough.
        if go { queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.drain(limit: 24) } }
    }

    func remove(_ anchors: [ARAnchor]) {
        let ids = anchors.filter { $0 is ARMeshAnchor }.map(\.identifier)
        guard !ids.isEmpty else { return }
        lock.lock(); for i in ids { dirty[i] = nil }; lock.unlock()
        queue.async { [self] in
            for i in ids { pieces[i] = nil; wires[i] = nil }
            report()
        }
    }

    func reset() {
        lock.lock(); dirty = [:]; lock.unlock()
        queue.async { [self] in pieces = [:]; wires = [:]; buildsWires = true; report() }
    }

    /// Memory is short: lets go of the drawn mesh and builds no more of it until `reset()`. The scan itself goes on.
    func dropWires() { queue.async { [self] in wires = [:]; buildsWires = false; report() } }

    /// One reduced anchor, newest version. On the harvest queue.
    private func keep(_ mesh: ScanMesh, id: UUID) {
        pieces[id] = mesh
        wires[id] = buildsWires ? device.flatMap { WirePiece(device: $0, mesh: mesh) } : nil
    }
    /// Takes the final anchors and returns the finished mesh on the harvest queue.
    func finish(_ anchors: [ARAnchor], _ done: @escaping (ScanMesh, Float) -> Void) {
        let final = anchors.compactMap { $0 as? ARMeshAnchor }
        queue.async { [self] in
            lock.lock(); dirty = [:]; lock.unlock()
            for a in final { autoreleasepool { pieces[a.identifier] = Self.convert(a) } }
            let r = MeshReducer.reduce(Array(pieces.values), voxel: Self.voxel, maxFaces: Self.maxFaces)
            done(r.mesh, r.voxel)
        }
    }

    /// The mesh so far, for a draft. Collecting goes on.
    func snapshot(_ done: @escaping (ScanMesh, Float) -> Void) {
        queue.async { [self] in
            lock.lock(); let rest = dirty; dirty = [:]; lock.unlock()
            for (id, a) in rest { autoreleasepool { keep(Self.convert(a), id: id) } }
            let r = MeshReducer.reduce(Array(pieces.values), voxel: Self.voxel, maxFaces: Self.maxFaces)
            done(r.mesh, r.voxel)
        }
    }

    /// The mesh of an earlier part of the walk, in the same coordinates.
    func adopt(_ mesh: ScanMesh) { queue.async { [self] in keep(mesh, id: UUID()); report() } }

    /// Runs after everything that was asked for before, so that writing and removing files keep their order.
    func afterwards(_ work: @escaping @Sendable () -> Void) { queue.async(execute: work) }

    /// A joined copy for the plan preview.
    func preview(_ done: @escaping (ScanMesh) -> Void) {
        queue.async { [self] in
            var r = MeshReducer(voxel: Self.voxel)
            for p in pieces.values { r.add(p) }
            done(r.finish())
        }
    }

    private func drain(limit: Int) {
        lock.lock()
        let batch = Array(dirty.values.prefix(limit))
        for a in batch { dirty[a.identifier] = nil }
        let more = !dirty.isEmpty
        scheduled = more
        lock.unlock()
        for a in batch {
            autoreleasepool { keep(Self.convert(a), id: a.identifier) }
        }
        report()
        if more { queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.drain(limit: limit) } }
    }

    private func report() { onChange?(Array(wires.values), pieces.values.reduce(0) { $0 + $1.faces.count }) }

    /// Reads one anchor into world coordinates and reduces it on the world grid.
    static func convert(_ anchor: ARMeshAnchor) -> ScanMesh {
        let g = anchor.geometry, t = anchor.transform
        var m = ScanMesh()
        guard g.vertices.format == .float3, g.faces.indexCountPerPrimitive == 3, g.faces.bytesPerIndex == 4 else { return m }
        let vp = g.vertices.buffer.contents().advanced(by: g.vertices.offset)
        m.positions.reserveCapacity(g.vertices.count)
        for i in 0..<g.vertices.count {
            let p = vp.advanced(by: i * g.vertices.stride).assumingMemoryBound(to: (Float, Float, Float).self).pointee
            let w = t * SIMD4(p.0, p.1, p.2, 1)
            m.positions.append(SIMD3(w.x, w.y, w.z))
        }
        let fp = g.faces.buffer.contents()
        var cls: (UnsafeRawPointer, Int, Int)?
        if let c = g.classification, c.format == .uchar {
            cls = (UnsafeRawPointer(c.buffer.contents().advanced(by: c.offset)), c.stride, c.count)
        }
        let hasNormals = g.normals.format == .float3 && g.normals.count == g.vertices.count
        let np = g.normals.buffer.contents().advanced(by: g.normals.offset)
        func normal(_ i: UInt32) -> SIMD3<Float> {
            let p = np.advanced(by: Int(i) * g.normals.stride).assumingMemoryBound(to: (Float, Float, Float).self).pointee
            let w = t * SIMD4(p.0, p.1, p.2, 0)
            return SIMD3(w.x, w.y, w.z)
        }
        m.faces.reserveCapacity(g.faces.count); m.classes.reserveCapacity(g.faces.count)
        let limit = UInt32(g.vertices.count)
        for f in 0..<g.faces.count {
            let i = fp.advanced(by: f * 12).assumingMemoryBound(to: (UInt32, UInt32, UInt32).self).pointee
            guard i.0 < limit, i.1 < limit, i.2 < limit else { continue }
            var face = SIMD3(i.0, i.1, i.2)
            if hasNormals {
                // The rest of the app relies on "counter-clockwise seen from the scanned side"; the vertex normals decide.
                let a = m.positions[Int(i.0)], b = m.positions[Int(i.1)], c = m.positions[Int(i.2)]
                if simd_dot(simd_cross(b - a, c - a), normal(i.0) + normal(i.1) + normal(i.2)) < 0 { face = SIMD3(i.0, i.2, i.1) }
            }
            m.faces.append(face)
            if let (p, stride, count) = cls, f < count {
                m.classes.append(SurfaceClass(rawValue: p.advanced(by: f * stride).load(as: UInt8.self)) ?? .none)
            } else { m.classes.append(.none) }
        }
        var r = MeshReducer(voxel: voxel)
        r.add(m)
        // Small bits stay for now; they may join a neighbouring anchor.
        return r.finish(minIsland: 0)
    }
}
#endif
