#if os(iOS)
import SwiftUI
import MetalKit
import ARKit
import Combine
import RadarKit
import XrayCore

/// Camera picture with the scan drawn into it. Reads the session's newest frame at the display's pace; a paused walk is
/// one still picture.
struct XrayCameraView: UIViewRepresentable {
    let engine: XrayEngine
    let renderer: XrayRenderer
    func makeUIView(context: Context) -> XrayMetalView { XrayMetalView(engine: engine, renderer: renderer) }
    func updateUIView(_ view: XrayMetalView, context: Context) {}
    static func dismantleUIView(_ view: XrayMetalView, coordinator: ()) { view.isPaused = true; view.delegate = nil }
}

final class XrayMetalView: MTKView, MTKViewDelegate {
    private weak var engine: XrayEngine?
    private let renderer: XrayRenderer
    private let textures: CameraTextures?
    private var labels: [UUID: UILabel] = [:]
    private var bag = Set<AnyCancellable>()
    /// Pictures drawn since the view was made.
    private(set) var drawn = 0

    init(engine: XrayEngine, renderer: XrayRenderer) {
        self.engine = engine; self.renderer = renderer
        textures = CameraTextures(device: renderer.device)
        super.init(frame: .zero, device: renderer.device)
        colorPixelFormat = XrayRenderer.colourFormat
        depthStencilPixelFormat = XrayRenderer.depthFormat
        clearColor = MTLClearColor(red: 0.055, green: 0.067, blue: 0.075, alpha: 1)
        clearDepth = 1; clearStencil = 0
        preferredFramesPerSecond = 60
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        delegate = self
        engine.$phase.map { $0 == .scanPaused }.removeDuplicates().sink { [weak self] in self?.rest($0) }.store(in: &bag)
        // The last pieces of the mesh arrive after the pause.
        engine.$scannedFaces.removeDuplicates().sink { [weak self] _ in self?.redraw() }.store(in: &bag)
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError() }

    private func rest(_ still: Bool) {
        enableSetNeedsDisplay = still
        isPaused = still
        redraw()
    }
    /// Once, when nothing draws by itself.
    private func redraw() { if isPaused { setNeedsDisplay() } }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { redraw() }

    func draw(in view: MTKView) {
        guard let engine, bounds.width > 0 else { return }
        drawn += 1
        guard let frame = engine.session.currentFrame else {
            if let pass = currentRenderPassDescriptor, let drawable = currentDrawable { renderer.clear(pass, present: drawable) }
            return
        }
        // A walk brings 30 camera pictures a second. A warm phone keeps a steady 30 instead of an uneven 60.
        let rate = engine.phase.isWalk || engine.isHot ? 30 : 60
        if preferredFramesPerSecond != rate { preferredFramesPerSecond = rate }

        let cam = frame.camera, size = bounds.size
        let c = cam.transform.columns.3, f = -cam.transform.columns.2
        let projection = cam.projectionMatrix(for: .portrait, viewportSize: size, zNear: 0.05, zFar: 40)
        var p = XrayPicture(view: cam.viewMatrix(for: .portrait), projection: projection, eye: SIMD3(c.x, c.y, c.z),
                            viewport: SIMD2(Float(drawableSize.width), Float(drawableSize.height)))
        p.scale = Float(contentScaleFactor)
        p.image = frame.displayTransform(for: .portrait, viewportSize: size).inverted()
        var keep: [AnyObject] = []
        if let y = textures?.texture(frame.capturedImage, plane: 0, .r8Unorm),
           let cbcr = textures?.texture(frame.capturedImage, plane: 1, .rg8Unorm) {
            p.luma = y.0; p.chroma = cbcr.0; keep += [y.1, cbcr.1]
        }
        switch engine.phase {
        case .scanning, .scanPaused: p.wires = engine.wires
        case .looking:
            let tan = SIMD2(1 / projection.columns.0.x, 1 / projection.columns.1.y)
            if let (w, open) = engine.aimWindow(eye: p.eye, forward: simd_normalize(SIMD3(f.x, f.y, f.z)), tanHalfFov: tan, time: frame.timestamp) {
                p.window = w; p.openness = open; p.geometry = engine.geometry
                if let d = frame.sceneDepth, let t = textures?.texture(d.depthMap, plane: 0, .r32Float) { p.depth = t.0; keep.append(t.1) }
                let now = XrayEngine.now
                p.tints = engine.live.tints(at: now); p.seen = engine.live.seen(at: now)
            }
        default: break
        }
        place(labels: p, engine: engine)
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        renderer.draw(p, pass: pass, present: drawable, keepAlive: keep)
        engine.publishAim(at: frame.timestamp)
    }

    /// Names of rooms and subjects that lie behind the window.
    private func place(labels p: XrayPicture, engine: XrayEngine) {
        var wanted: [UUID: (String, SIMD3<Float>, CGFloat, Bool)] = [:]
        if let w = p.window, p.openness > 0.9, let plan = engine.plan {
            for r in plan.regions where !r.outline.isEmpty {
                wanted[r.id] = (r.room.name, SIMD3(r.anchor.x, plan.floorY + 0.05, r.anchor.y), 1, false)
            }
            for s in p.seen {
                // Above the drawn figure: a cat on a sofa is higher up than it is tall.
                let top = s.subject.outline.isEmpty ? s.subject.height : max(s.subject.height, s.subject.outlineTop)
                wanted[s.id] = (s.subject.subject.title, s.subject.position + SIMD3(0, top + 0.15, 0), CGFloat(s.opacity), true)
            }
            let vp = p.projection * p.view, plane = w.behindPlane
            wanted = wanted.filter { _, v in
                guard simd_dot(plane, SIMD4(v.1, 1)) > 0.2 else { return false }
                // Inside the cut: project the label's sight line onto the wall.
                let d = v.1 - p.eye, along = simd_dot(d, -w.normal)
                guard along > 0.1 else { return false }
                let hit = p.eye + d * (simd_dot(w.centre - p.eye, -w.normal) / along) - w.centre
                let q = vp * SIMD4(v.1, 1)
                return q.w > 0.1 && abs(simd_dot(hit, w.right)) < w.half.x && abs(hit.y) < w.half.y
            }
            for (id, v) in wanted {
                let q = vp * SIMD4(v.1, 1)
                let label = labels[id] ?? make(id)
                label.text = " \(v.0) "
                label.textColor = UIColor(v.3 ? Theme.motion : Theme.text)
                label.alpha = v.2
                label.sizeToFit()
                label.center = CGPoint(x: CGFloat(q.x / q.w * 0.5 + 0.5) * bounds.width, y: CGFloat(0.5 - q.y / q.w * 0.5) * bounds.height)
            }
        }
        for (id, l) in labels where wanted[id] == nil { l.removeFromSuperview(); labels[id] = nil }
    }
    private func make(_ id: UUID) -> UILabel {
        let l = UILabel()
        l.font = .preferredFont(forTextStyle: .footnote).withWeight(.semibold)
        l.backgroundColor = UIColor(Theme.ink).withAlphaComponent(0.7)
        l.layer.cornerRadius = 5; l.clipsToBounds = true
        labels[id] = l; addSubview(l)
        return l
    }
}

private extension UIFont {
    func withWeight(_ w: UIFont.Weight) -> UIFont { UIFont(descriptor: fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: w]]), size: pointSize) }
}
#endif
