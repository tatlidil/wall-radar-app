#if os(iOS)
import SwiftUI
import RadarKit
import LinkCore

/// What the room phone sees, as measured outlines on a common metre scale, each at the height it was seen at: legs
/// behind a sofa are left out. Someone without a measured outline is a
/// plain ring; no body is ever drawn for them.
struct FrontView: View {
    let frame: SubjectFrame
    let now: TimeInterval

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            figures
            Text(L("Yerdeki çizgilerin arası 1 metre.", "The marks on the floor are 1 metre apart.")).font(.caption).foregroundStyle(Theme.dim).accessibilityHidden(true)
        }
    }

    private var figures: some View {
        Canvas { context, size in
            let items = frame.subjects.map { ($0, ViewerReading.relative($0, in: frame)) }.sorted { $0.1.y > $1.1.y }
            let reach = CGFloat(max(items.map { abs($0.1.x) + 0.8 }.max() ?? 0, 2.5))
            let ground = size.height - 8
            let scale = min(size.width / (2 * reach), (ground - 18) / 2.1)
            var line = Path(); line.move(to: CGPoint(x: 0, y: ground)); line.addLine(to: CGPoint(x: size.width, y: ground))
            context.stroke(line, with: .color(Theme.line), lineWidth: 1)
            for metre in -Int(reach)...Int(reach) {
                let x = size.width / 2 + CGFloat(metre) * scale
                var tick = Path(); tick.move(to: CGPoint(x: x, y: ground)); tick.addLine(to: CGPoint(x: x, y: ground + 5))
                context.stroke(tick, with: .color(Theme.line), lineWidth: 1)
            }
            for (item, place) in items {
                let x = size.width / 2 + CGFloat(place.x) * scale
                let color = SubjectStyle.color(item, now: now)
                if let figure = item.figure {
                    var shape = Path()
                    shape.addLines(figure.map { CGPoint(x: x + CGFloat($0.x) * scale, y: ground - CGFloat($0.y) * scale) })
                    shape.closeSubpath()
                    context.fill(shape, with: .color(color.opacity(0.25)))
                    context.stroke(shape, with: .color(color), lineWidth: 1.5)
                } else {
                    context.stroke(Path(ellipseIn: CGRect(x: x - 9, y: ground - 18, width: 18, height: 18)), with: .color(color), lineWidth: 2)
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(L("Oda telefonunun gördüğü. ", "What the room phone sees. ") + ViewerReading.summary(frame))
    }
}

/// The room from above, room phone at the bottom looking up.
struct PlanView: View {
    let frame: SubjectFrame
    let now: TimeInterval

    var body: some View {
        Canvas { context, size in
            let items = frame.subjects.map { ($0, ViewerReading.relative($0, in: frame)) }
            let reach = max(items.map { max($0.1.y, abs($0.1.x)) + 0.6 }.max() ?? 0, 4)
            let origin = CGPoint(x: size.width / 2, y: size.height - 14)
            let scale = min((size.height - 26) / CGFloat(reach), size.width / 2 / CGFloat(reach) * 1.15)
            for ring in 1...Int(reach.rounded(.up)) {
                let r = CGFloat(ring) * scale
                var arc = Path(); arc.addArc(center: origin, radius: r, startAngle: .degrees(205), endAngle: .degrees(335), clockwise: false)
                context.stroke(arc, with: .color(Theme.line), lineWidth: 1)
                context.draw(Text("\(ring) m").font(.caption2).foregroundStyle(Theme.dim), at: CGPoint(x: origin.x + r * 0.906, y: origin.y - r * 0.423), anchor: .top)
            }
            context.fill(Path(ellipseIn: CGRect(x: origin.x - 4, y: origin.y - 4, width: 8, height: 8)), with: .color(Theme.text))
            for (item, place) in items {
                let point = CGPoint(x: origin.x + CGFloat(place.x) * scale, y: origin.y - CGFloat(place.y) * scale), color = SubjectStyle.color(item, now: now)
                context.fill(Path(ellipseIn: CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14)), with: .color(color))
                context.draw(Text(item.tracked.subject.title).font(.caption).foregroundStyle(color), at: CGPoint(x: point.x + 11, y: point.y), anchor: .leading)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(L("Odanın üstten görünüşü. ", "The room from above. ") + frame.subjects.map { "\($0.tracked.subject.title) \(ViewerReading.metres(ViewerReading.distance($0, in: frame)))" }.joined(separator: ", "))
    }
}

enum SubjectStyle {
    /// Orange while moving, white while that cannot be told, grey once the measurement is getting old.
    static func color(_ item: PlacedSubject, now: TimeInterval) -> Color {
        guard now - item.tracked.time <= 0.5 else { return Theme.dim }
        return switch item.movement { case .moving: Theme.motion; case .still: Theme.calm; case .unknown: Theme.text }
    }
    /// The same answer that goes out as `Evidence`.
    static func note(_ item: PlacedSubject, now: TimeInterval) -> String {
        guard now - item.tracked.time <= 0.5 else { return L("az önce", "a moment ago") }
        return switch item.movement {
        case .moving: L("hareketli", "moving")
        case .still: L("duruyor", "still")
        case .unknown: L("hareketi henüz belli değil", "not clear yet if moving")
        }
    }
}
#endif
