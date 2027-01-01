#if os(iOS)
import Foundation
import Metal
import CoreVideo
import CoreGraphics
import simd
import RadarKit
import XrayCore

/// GPU copy of a saved scan. Immutable, so it can be built away from the main thread.
final class ScanGeometry: @unchecked Sendable {
    struct Part { var box: Box; var indices: Range<Int>; var lines: Range<Int> }
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let lines: MTLBuffer
    let parts: [Part]
    /// Room floors as triangles, three centimetres above the floor.
    let floors: [UUID: (buffer: MTLBuffer, count: Int)]

    init?(device: MTLDevice, scan: RoomScan, plan: HousePlan) {
        var v: [Float] = [], idx: [UInt32] = [], ln: [LineInstance] = [], parts: [Part] = []
        for c in scan.chunks {
            let m = MeshPacker.unpack(c)
            let base = UInt32(v.count / 3), i0 = idx.count, l0 = ln.count
            for p in m.positions { v.append(p.x); v.append(p.y); v.append(p.z) }
            for (f, t) in m.faces.enumerated() {
                // The ceiling is only noise in this picture.
                if m.classes[f] == .ceiling { continue }
                let n = m.areaNormal(f)
                if n.y < -0.7 * simd_length(n) { continue }
                idx.append(t.x + base); idx.append(t.y + base); idx.append(t.z + base)
            }
            for l in ContourBuilder.lines(m, floorY: plan.floorY) {
                ln.append(LineInstance(a: SIMD4(l.a, Float(l.cls.rawValue)), b: SIMD4(l.b, 1), n: SIMD4(l.normal, 0)))
            }
            parts.append(Part(box: m.bounds, indices: i0..<idx.count, lines: l0..<ln.count))
        }
        guard !v.isEmpty, !idx.isEmpty,
              let vb = device.makeBuffer(bytes: v, length: v.count * 4, options: .storageModeShared),
              let ib = device.makeBuffer(bytes: idx, length: idx.count * 4, options: .storageModeShared) else { return nil }
        if ln.isEmpty { ln.append(LineInstance(a: .zero, b: .zero, n: .zero)) }
        guard let lb = device.makeBuffer(bytes: ln, length: ln.count * MemoryLayout<LineInstance>.stride, options: .storageModeShared) else { return nil }
        vertices = vb; indices = ib; lines = lb; self.parts = parts
        var floors: [UUID: (buffer: MTLBuffer, count: Int)] = [:]
        for r in plan.regions {
            guard let t = Polyline.triangulate(r.outline) else { continue }
            let f = t.flatMap { [$0.x, $0.y, $0.z] }.flatMap { i -> [Float] in
                let p = r.outline[Int(i)]; return [p.x, plan.floorY + 0.03, p.y]
            }
            if let b = device.makeBuffer(bytes: f, length: f.count * 4, options: .storageModeShared) { floors[r.id] = (b, f.count / 3) }
        }
        self.floors = floors
    }
}

struct LineInstance { var a: SIMD4<Float>; var b: SIMD4<Float>; var n: SIMD4<Float> }

/// Mesh of one AR anchor while scanning.
final class WirePiece: @unchecked Sendable {
    let box: Box
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let count: Int
    init?(device: MTLDevice, mesh: ScanMesh) {
        guard !mesh.faces.isEmpty else { return nil }
        var v: [Float] = []; v.reserveCapacity(mesh.positions.count * 3)
        for p in mesh.positions { v.append(p.x); v.append(p.y); v.append(p.z) }
        let i = mesh.faces.flatMap { [$0.x, $0.y, $0.z] }
        guard let vb = device.makeBuffer(bytes: v, length: v.count * 4, options: .storageModeShared),
              let ib = device.makeBuffer(bytes: i, length: i.count * 4, options: .storageModeShared) else { return nil }
        vertices = vb; indices = ib; count = i.count; box = mesh.bounds
    }
}

/// Everything one picture depends on. Has no ARKit types, so the picture can also be drawn without a camera.
struct XrayPicture {
    var view: simd_float4x4
    var projection: simd_float4x4
    var eye: SIMD3<Float>
    /// Pixels.
    var viewport: SIMD2<Float>
    /// View uv to camera image uv.
    var image: CGAffineTransform = .identity
    var luma: MTLTexture?
    var chroma: MTLTexture?
    var depth: MTLTexture?
    var window: WallWindow?
    var openness: Float = 0
    var geometry: ScanGeometry?
    var tints: [LiveLayer.Tint] = []
    var seen: [LiveLayer.Seen] = []
    var wires: [WirePiece] = []
    var scale: Float = 3
}

/// Compiling its shaders can take a second the first time, so it is made away from the main thread and kept. It draws
/// from one thread at a time.
final class XrayRenderer: @unchecked Sendable {
    static let colourFormat: MTLPixelFormat = .bgra8Unorm
    static let depthFormat: MTLPixelFormat = .depth32Float_stencil8

    private struct Uniforms {
        var viewProjection: simd_float4x4
        var eye: SIMD4<Float>
        var plane: SIMD4<Float>
        var imageMatrix: SIMD4<Float>
        var imageOffset: SIMD2<Float>
        var viewport: SIMD2<Float>
        var fade: SIMD2<Float>
        var lineWidth: Float
        var hasDepth: Float
    }
    private struct WindowInfo { var centre: SIMD4<Float>; var right: SIMD4<Float>; var half: SIMD4<Float>; var colour: SIMD4<Float> }

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let image, cut, rim, surface, wire, flat, line: MTLRenderPipelineState
    private let always, stencilWrite, content, overlay, onTop, wireDepth: MTLDepthStencilState
    private let dummyDepth: MTLTexture
    private let scratch: [MTLBuffer]
    private let inFlight = DispatchSemaphore(value: 3)
    private var turn = 0
    private static let scratchSize = 256 * 1024

    init(device: MTLDevice) throws {
        self.device = device
        guard let q = device.makeCommandQueue() else { throw CocoaError(.featureUnsupported) }
        queue = q
        let lib = try device.makeLibrary(source: xrayShaderSource, options: nil)
        func pipe(_ v: String, _ f: String, blend: Bool, colour: Bool = true) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v); d.fragmentFunction = lib.makeFunction(name: f)
            d.depthAttachmentPixelFormat = Self.depthFormat; d.stencilAttachmentPixelFormat = Self.depthFormat
            let c = d.colorAttachments[0]!
            c.pixelFormat = Self.colourFormat
            if blend {
                c.isBlendingEnabled = true
                c.sourceRGBBlendFactor = .sourceAlpha; c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                c.sourceAlphaBlendFactor = .one; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        image = try pipe("imageVertex", "imageFragment", blend: false)
        cut = try pipe("windowVertex", "windowCut", blend: true)
        rim = try pipe("windowVertex", "windowRim", blend: true)
        surface = try pipe("surfaceVertex", "surfaceFragment", blend: false)
        wire = try pipe("wireVertex", "wireFragment", blend: true)
        flat = try pipe("flatVertex", "flatFragment", blend: true)
        line = try pipe("lineVertex", "lineFragment", blend: true)

        func depth(_ compare: MTLCompareFunction, write: Bool, stencil: MTLCompareFunction?, set: Bool = false) -> MTLDepthStencilState {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = compare; d.isDepthWriteEnabled = write
            if let stencil {
                let s = MTLStencilDescriptor()
                s.stencilCompareFunction = stencil; s.depthStencilPassOperation = set ? .replace : .keep
                d.frontFaceStencil = s; d.backFaceStencil = s
            }
            return device.makeDepthStencilState(descriptor: d)!
        }
        always = depth(.always, write: false, stencil: nil)
        stencilWrite = depth(.always, write: false, stencil: .always, set: true)
        content = depth(.lessEqual, write: true, stencil: .equal)
        overlay = depth(.lessEqual, write: false, stencil: .equal)
        onTop = depth(.always, write: false, stencil: .equal)
        wireDepth = depth(.lessEqual, write: true, stencil: nil)

        let t = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: 1, height: 1, mipmapped: false)
        t.usage = .shaderRead; t.storageMode = .private
        guard let dummy = device.makeTexture(descriptor: t) else { throw CocoaError(.featureUnsupported) }
        dummyDepth = dummy
        scratch = (0..<3).compactMap { _ in device.makeBuffer(length: Self.scratchSize, options: .storageModeShared) }
        guard scratch.count == 3 else { throw CocoaError(.featureUnsupported) }
    }

    /// Draws and commits. `finished` runs on a Metal thread.
    func draw(_ p: XrayPicture, pass: MTLRenderPassDescriptor, present drawable: MTLDrawable? = nil,
              keepAlive: [AnyObject] = [], finished: (@Sendable () -> Void)? = nil) {
        inFlight.wait()
        guard let cb = queue.makeCommandBuffer(), let e = cb.makeRenderCommandEncoder(descriptor: pass) else { inFlight.signal(); return }
        turn = (turn + 1) % 3
        encode(p, e, scratch[turn])
        e.endEncoding()
        if let drawable { cb.present(drawable) }
        let sem = inFlight
        // The camera textures must outlive the GPU work.
        cb.addCompletedHandler { _ in _ = keepAlive; sem.signal(); finished?() }
        cb.commit()
    }

    /// Nothing but the background, while there is no camera picture yet.
    func clear(_ pass: MTLRenderPassDescriptor, present drawable: MTLDrawable) {
        guard let cb = queue.makeCommandBuffer(), let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        e.endEncoding()
        cb.present(drawable); cb.commit()
    }

    private func encode(_ p: XrayPicture, _ e: MTLRenderCommandEncoder, _ scratch: MTLBuffer) {
        let vp = p.projection * p.view
        let inv = p.image
        var u = Uniforms(viewProjection: vp, eye: SIMD4(p.eye, 1), plane: SIMD4(0, 0, 0, 1),
                         imageMatrix: SIMD4(Float(inv.a), Float(inv.b), Float(inv.c), Float(inv.d)),
                         imageOffset: SIMD2(Float(inv.tx), Float(inv.ty)), viewport: p.viewport,
                         fade: SIMD2(0.5, 6), lineWidth: 1.5 * p.scale, hasDepth: p.depth == nil ? 0 : 1)
        func setUniforms() {
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        }
        setUniforms()
        // ARKit meshes are counter-clockwise seen from the scanned side.
        e.setFrontFacing(.counterClockwise)

        if let y = p.luma, let c = p.chroma {
            e.setRenderPipelineState(image); e.setDepthStencilState(always)
            e.setFragmentTexture(y, index: 0); e.setFragmentTexture(c, index: 1)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        let frustum = Frustum(viewProjection: vp)

        if !p.wires.isEmpty {
            e.setRenderPipelineState(wire); e.setDepthStencilState(wireDepth)
            e.setTriangleFillMode(.lines)
            for w in p.wires where frustum.intersects(w.box) && distance(w.box, p.eye) < 4.5 {
                e.setVertexBuffer(w.vertices, offset: 0, index: 0)
                e.drawIndexedPrimitives(type: .triangle, indexCount: w.count, indexType: .uint32, indexBuffer: w.indices, indexBufferOffset: 0)
            }
            e.setTriangleFillMode(.fill)
        }

        guard let window = p.window, p.openness > 0.01, let g = p.geometry else { return }
        let ease = p.openness * p.openness * (3 - 2 * p.openness)
        var info = WindowInfo(centre: SIMD4(window.centre, 1), right: SIMD4(window.right, 0),
                              half: SIMD4(window.half.x * ease, window.half.y * ease, 0, 0), colour: SIMD4(0.055, 0.067, 0.075, 1))
        u.plane = window.behindPlane
        setUniforms()
        e.setStencilReferenceValue(1)
        e.setVertexBytes(&info, length: MemoryLayout<WindowInfo>.stride, index: 2)
        e.setFragmentBytes(&info, length: MemoryLayout<WindowInfo>.stride, index: 2)
        e.setFragmentTexture(p.depth ?? dummyDepth, index: 0)
        e.setRenderPipelineState(cut); e.setDepthStencilState(stencilWrite); e.setCullMode(.none)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        let n = SIMD3(u.plane.x, u.plane.y, u.plane.z)
        let visible = g.parts.filter { $0.box.reaches(beyond: n, u.plane.w - 0.04) && frustum.intersects($0.box) }
        // The far side of the wall faces away and is culled: that is what makes the room behind visible.
        e.setRenderPipelineState(surface); e.setDepthStencilState(content); e.setCullMode(.back)
        e.setDepthBias(4, slopeScale: 2, clamp: 0.01)
        e.setVertexBuffer(g.vertices, offset: 0, index: 0)
        for part in visible where !part.indices.isEmpty {
            e.drawIndexedPrimitives(type: .triangle, indexCount: part.indices.count, indexType: .uint32,
                                    indexBuffer: g.indices, indexBufferOffset: part.indices.lowerBound * 4)
        }
        e.setDepthBias(0, slopeScale: 0, clamp: 0); e.setCullMode(.none)

        e.setRenderPipelineState(flat); e.setDepthStencilState(overlay)
        for t in p.tints {
            guard let f = g.floors[t.roomID] else { continue }
            var c = SIMD4<Float>(1, 0.64, 0.25, 0.42 * Float(t.strength))
            e.setFragmentBytes(&c, length: 16, index: 2)
            e.setVertexBuffer(f.buffer, offset: 0, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: f.count)
        }

        e.setRenderPipelineState(line)
        e.setVertexBuffer(g.lines, offset: 0, index: 0)
        for part in visible where !part.lines.isEmpty {
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4,
                             instanceCount: part.lines.count, baseInstance: part.lines.lowerBound)
        }

        subjects(p, e, scratch)

        e.setFragmentBytes(&info, length: MemoryLayout<WindowInfo>.stride, index: 2)
        e.setVertexBytes(&info, length: MemoryLayout<WindowInfo>.stride, index: 2)
        e.setFragmentTexture(p.depth ?? dummyDepth, index: 0)
        e.setRenderPipelineState(rim); e.setDepthStencilState(always)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// Measured outline as a flat shape, or ring and pole when there is none. Drawn over furniture: the camera in the
    /// room saw the subject, even if a cupboard stands between it and the viewer.
    private func subjects(_ p: XrayPicture, _ e: MTLRenderCommandEncoder, _ scratch: MTLBuffer) {
        var used = 0
        func place<T>(_ a: [T]) -> Int? {
            let size = a.count * MemoryLayout<T>.stride, at = (used + 255) & ~255
            guard size > 0, at + size <= Self.scratchSize else { return nil }
            a.withUnsafeBytes { scratch.contents().advanced(by: at).copyMemory(from: $0.baseAddress!, byteCount: size) }
            used = at + size
            return at
        }
        e.setDepthStencilState(onTop)
        for s in p.seen {
            var lines: [LineInstance] = []
            func add(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
                lines.append(LineInstance(a: SIMD4(a, 20), b: SIMD4(b, s.opacity), n: .zero))
            }
            if let sil = Silhouette.make(s.subject, width: s.width, eye: p.eye, seenFrom: s.camera) {
                let v = sil.triangles.flatMap { [$0.x, $0.y, $0.z] }.flatMap { i -> [Float] in let q = sil.points[Int(i)]; return [q.x, q.y, q.z] }
                if let at = place(v) {
                    var c = SIMD4<Float>(1, 0.64, 0.25, 0.5 * s.opacity)
                    e.setRenderPipelineState(flat)
                    e.setFragmentBytes(&c, length: 16, index: 2)
                    e.setVertexBuffer(scratch, offset: at, index: 0)
                    e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: v.count / 3)
                }
                for i in sil.points.indices { add(sil.points[i], sil.points[(i + 1) % sil.points.count]) }
            } else {
                let c = s.subject.position, r: Float = 0.2, up = SIMD3<Float>(0, 0.02, 0)
                for i in 0..<24 {
                    let a = Float(i) / 12 * .pi, b = Float(i + 1) / 12 * .pi
                    add(c + up + SIMD3(cos(a), 0, sin(a)) * r, c + up + SIMD3(cos(b), 0, sin(b)) * r)
                }
                if s.subject.height > 0.05, s.subject.height < 2.5 { add(c, c + SIMD3(0, s.subject.height, 0)) }
            }
            if let at = place(lines) {
                e.setRenderPipelineState(line)
                e.setVertexBuffer(scratch, offset: at, index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: lines.count)
            }
        }
    }

    private func distance(_ b: Box, _ p: SIMD3<Float>) -> Float { simd_distance(p, simd_clamp(p, b.min, b.max)) }
}

/// Wraps the camera's pixel buffers as Metal textures without copying.
final class CameraTextures {
    private var cache: CVMetalTextureCache?
    init(device: MTLDevice) { CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) }

    func texture(_ b: CVPixelBuffer, plane: Int, _ format: MTLPixelFormat) -> (MTLTexture, CVMetalTexture)? {
        guard let cache else { return nil }
        let planar = CVPixelBufferIsPlanar(b)
        let w = planar ? CVPixelBufferGetWidthOfPlane(b, plane) : CVPixelBufferGetWidth(b)
        let h = planar ? CVPixelBufferGetHeightOfPlane(b, plane) : CVPixelBufferGetHeight(b)
        var t: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, b, nil, format, w, h, plane, &t) == kCVReturnSuccess,
              let t, let m = CVMetalTextureGetTexture(t) else { return nil }
        return (m, t)
    }
    func flush() { if let cache { CVMetalTextureCacheFlush(cache, 0) } }
}
#endif
