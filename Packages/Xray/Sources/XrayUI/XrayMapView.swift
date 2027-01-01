#if os(iOS)
import SwiftUI
import RadarKit
import XrayCore
import simd

/// Floor plan from the scan, with live marks on top. Needs no camera once a scan exists.
public struct XrayMapView: View {
    @ObservedObject var engine: XrayEngine
    let caption: Bool
    private var planHeight: CGFloat?
    /// - Parameter caption: scan date and the meaning of the colours below the plan. Turn it off only when the
    ///   surrounding screen already shows `engine.stamp`.
    public init(engine: XrayEngine, caption: Bool = true) { self.engine = engine; self.caption = caption }
    init(engine: XrayEngine, planHeight: CGFloat?) { self.init(engine: engine); self.planHeight = planHeight }

    public var body: some View {
        let quiet = engine.live.isEmpty(at: XrayEngine.now)
        TimelineView(.animation(minimumInterval: 0.1, paused: quiet)) { _ in
            let now = XrayEngine.now
            let tints = engine.live.tints(at: now), seen = engine.live.seen(at: now)
            VStack(alignment: .leading, spacing: 10) {
                if let plan = engine.plan, !plan.isEmpty {
                    PlanCanvas(plan: plan, tints: tints, seen: seen, pose: engine.pose)
                        .frame(height: planHeight)
                        .accessibilityElement()
                        .accessibilityLabel(spoken(plan, tints, seen))
                } else {
                    Text(L("Henüz tarama yok.", "No scan yet.")).font(.body).foregroundStyle(Theme.dim)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if caption {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(tints) { t in
                            let by = "(\(Words.list(t.sources.map(\.title))), \(Words.ago(t.age)))"
                            Label(L("\(name(t.roomID)): yakınında hareket sezildi \(by)", "\(name(t.roomID)): movement sensed nearby \(by)"),
                                  systemImage: "square.fill")
                                .foregroundStyle(Theme.motion)
                        }
                        if !seen.isEmpty {
                            let who = Words.list(seen.map { $0.subject.subject.title.lowercased(with: AppLanguage.current.locale) })
                            Label(L("Kamerayla görülen: \(who)", "Seen by the camera: \(who)"), systemImage: "circle.fill")
                                .foregroundStyle(Theme.motion)
                        }
                        if let s = engine.stamp { Text(s).foregroundStyle(engine.simulated ? Theme.warn : Theme.dim) }
                    }
                    .font(.footnote).fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func name(_ id: UUID) -> String { engine.mappedRooms.first { $0.id == id }?.room.name ?? L("Adsız oda", "Unnamed room") }

    private func spoken(_ plan: HousePlan, _ tints: [LiveLayer.Tint], _ seen: [LiveLayer.Seen]) -> String {
        var s = L("Ev planı.", "Plan of the home.")
        if !plan.regions.isEmpty {
            let names = plan.regions.map(\.room.name).joined(separator: ", ")
            s += L(" Odalar: \(names).", " Rooms: \(names).")
        }
        if let r = engine.currentRoom { s += L(" Telefonun yeri: \(r.name).", " The phone is in: \(r.name).") }
        for t in tints { s += L(" \(name(t.roomID)): yakınında hareket sezildi.", " \(name(t.roomID)): movement sensed nearby.") }
        for v in seen {
            let p = SIMD2(v.subject.position.x, v.subject.position.z)
            let what = v.subject.subject.title
            if let room = plan.room(at: p) { s += L(" Kamera \(room.name) içinde görüyor: \(what).", " The camera sees in \(room.name): \(what).") }
            else { s += L(" Kamera görüyor: \(what).", " The camera sees: \(what).") }
        }
        return s
    }
}

public extension XrayEngine {
    /// "Tarama: 27 Aralık 22:15, canlı değil", to be shown wherever scan geometry is drawn.
    var stamp: String? { scannedAt.map { Advisor.stamp($0, simulated: simulated) } }
}

struct PlanCanvas: View {
    let plan: HousePlan
    var tints: [LiveLayer.Tint] = []
    var seen: [LiveLayer.Seen] = []
    var pose: XrayPose?
    var names = true
    @ScaledMetric(relativeTo: .footnote) private var fontSize: CGFloat = 14

    var body: some View {
        Canvas { ctx, size in draw(ctx, size) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Plan to screen: turned so walls run straight, long side along the long side of the view.
    struct Fit {
        var c: Float, s: Float, scale: CGFloat, offset: CGPoint
        init(_ plan: HousePlan, _ size: CGSize) {
            func measure(_ a: Float) -> (SIMD2<Float>, SIMD2<Float>) {
                var lo = SIMD2<Float>(repeating: .infinity), hi = -lo
                func add(_ p: SIMD2<Float>) {
                    let q = SIMD2(p.x * cos(a) - p.y * sin(a), p.x * sin(a) + p.y * cos(a)); lo = simd_min(lo, q); hi = simd_max(hi, q)
                }
                for l in plan.lines { add(l.a); add(l.b) }
                for r in plan.regions { r.outline.forEach(add) }
                if !(lo.x <= hi.x) {
                    for p in [plan.boundsMin, plan.boundsMax, SIMD2(plan.boundsMin.x, plan.boundsMax.y), SIMD2(plan.boundsMax.x, plan.boundsMin.y)] { add(p) }
                }
                return (lo, hi)
            }
            var a = plan.alignment
            var (lo, hi) = measure(a)
            let d = hi - lo
            if (d.x > d.y * 1.05) != (size.width > size.height * 1.05) { a += .pi / 2; (lo, hi) = measure(a) }
            let e = simd_max(hi - lo, SIMD2(repeating: 0.5)), pad: CGFloat = 14
            scale = max(min((size.width - 2 * pad) / CGFloat(e.x), (size.height - 2 * pad) / CGFloat(e.y)), 1)
            c = cos(a); s = sin(a)
            let mid = (lo + hi) / 2
            offset = CGPoint(x: size.width / 2 - CGFloat(mid.x) * scale, y: size.height / 2 - CGFloat(mid.y) * scale)
        }
        func turn(_ p: SIMD2<Float>) -> SIMD2<Float> { SIMD2(p.x * c - p.y * s, p.x * s + p.y * c) }
        func callAsFunction(_ p: SIMD2<Float>) -> CGPoint {
            let q = turn(p)
            return CGPoint(x: CGFloat(q.x) * scale + offset.x, y: CGFloat(q.y) * scale + offset.y)
        }
    }

    /// The plan does not grow with the text, so its labels stop growing where they would cover the rooms.
    private var labelSize: CGFloat { min(fontSize, 19) }

    private func draw(_ ctx: GraphicsContext, _ size: CGSize) {
        guard size.width > 40, size.height > 40 else { return }
        let fit = Fit(plan, size)
        for r in plan.regions where r.outline.count > 2 {
            let path = Path { p in p.addLines(r.outline.map(fit.callAsFunction)); p.closeSubpath() }
            ctx.fill(path, with: .color(Theme.panel))
            if let t = tints.first(where: { $0.roomID == r.id }) { ctx.fill(path, with: .color(Theme.motion.opacity(0.4 * t.strength))) }
        }
        var walls = Path(), doors = Path(), objects = Path()
        for l in plan.lines {
            let a = fit(l.a), b = fit(l.b)
            switch l.kind {
            case .wall, .window: walls.move(to: a); walls.addLine(to: b)
            case .door: doors.move(to: a); doors.addLine(to: b)
            case .object: objects.move(to: a); objects.addLine(to: b)
            }
        }
        ctx.stroke(objects, with: .color(Theme.calm.opacity(0.55)), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        ctx.stroke(doors, with: .color(Theme.dim), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 3]))
        ctx.stroke(walls, with: .color(Theme.text), style: StrokeStyle(lineWidth: names ? 2 : 1.2, lineCap: .round))
        if names {
            for r in plan.regions where !r.outline.isEmpty {
                let t = ctx.resolve(Text(r.room.name).font(.system(size: labelSize, weight: .medium)).foregroundStyle(Theme.text))
                let s = t.measure(in: CGSize(width: size.width / 2, height: 80))
                var p = fit(r.anchor)
                // Below a marker that would otherwise lie under the name, or above it near the lower edge.
                if let m = seen.map({ fit(SIMD2($0.subject.position.x, $0.subject.position.z)) })
                    .first(where: { abs($0.x - p.x) < s.width / 2 + 24 && p.y - $0.y < s.height / 2 + 8 && $0.y - p.y < 1.5 * s.height + 10 }) {
                    p.y = m.y + s.height / 2 + 10
                    if p.y + s.height / 2 > size.height { p.y = m.y - 1.5 * s.height - 12 }
                }
                let box = CGRect(x: p.x - s.width / 2 - 4, y: p.y - s.height / 2 - 1, width: s.width + 8, height: s.height + 2)
                ctx.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(Theme.ink.opacity(0.55)))
                ctx.draw(t, in: box.insetBy(dx: 4, dy: 1))
            }
        }
        for v in seen {
            let p = fit(SIMD2(v.subject.position.x, v.subject.position.z)), o = Double(v.opacity)
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12)), with: .color(Theme.motion.opacity(o)))
            if names {
                ctx.draw(Text(v.subject.subject.title).font(.system(size: labelSize * 0.9, weight: .semibold)).foregroundStyle(Theme.motion.opacity(o)),
                         at: CGPoint(x: p.x, y: p.y - 8), anchor: .bottom)
            }
        }
        if let pose {
            let p = fit(SIMD2(pose.position.x, pose.position.z))
            let f = fit.turn(SIMD2(pose.forward.x, pose.forward.z))
            if simd_length(f) > 0.2 {
                let a = Angle(radians: Double(atan2(f.y, f.x)))
                let cone = Path { q in q.move(to: p); q.addArc(center: p, radius: 26, startAngle: a - .degrees(24), endAngle: a + .degrees(24), clockwise: false); q.closeSubpath() }
                ctx.fill(cone, with: .color(Theme.text.opacity(0.3)))
            }
            ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(Theme.text))
            ctx.stroke(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(Theme.ink), lineWidth: 1.5)
        }
    }
}
#endif
