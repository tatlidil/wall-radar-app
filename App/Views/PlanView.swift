import SwiftUI
import RadarKit
import simd

/// The scanned plan with what is being measured now on top of it. The rooms are drawn once; only the markers move.
struct PlanPanel: View {
    let home: HomePlan
    @ObservedObject var live: LiveReading
    let markers: Markers

    var body: some View {
        let r = live.picture.reading
        let moving = r.status == .motion || r.hintsMotion ? r.watchedRooms : []
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                PlanRooms(home: home, highlighted: Set(moving), certain: r.status == .motion).equatable()
                PlanMarkers(home: home, markers: markers, moving: moving)
            }
            .frame(height: 210)
            PlanCaption(plan: home.plan, markers: markers)
        }
        .panel()
    }
}

private struct PlanCaption: View {
    let plan: FloorPlan
    let markers: Markers
    @State private var hasMarkers = false
    var body: some View {
        TimelineView(.periodic(from: .now, by: 3600)) { t in
            Text([plan.simulated ? L("Örnek plan.", "Sample plan.")
                    : L("Plan \(ago(t.date)) tarandı.", "Scanned \(ago(t.date))."),
                  !hasMarkers ? "" : L("İşaretler ikinci telefonun kamerasından.", "Markers come from the second phone’s camera.")].joined(separator: " "))
                .keepingLines(2, smallest: 0.8).font(.footnote).foregroundStyle(Theme.dim)
        }
        .onReceive(markers.$subjects.map { !$0.isEmpty }.removeDuplicates()) { hasMarkers = $0 }
    }
    private func ago(_ now: Date) -> String { Words.ago(now.timeIntervalSinceReferenceDate - plan.scannedAt) }
}

/// Top view of the scan.
private struct PlanRooms: View, Equatable {
    let home: HomePlan
    let highlighted: Set<UUID>
    let certain: Bool
    @ScaledMetric(relativeTo: .caption) private var label = 13.0
    nonisolated static func == (a: Self, b: Self) -> Bool { a.home == b.home && a.highlighted == b.highlighted && a.certain == b.certain }

    var body: some View {
        Canvas { ctx, size in
            let at = home.mapping(size)
            for r in home.plan.rooms where r.outline.count > 2 {
                var path = Path(); path.addLines(r.outline.map(at)); path.closeSubpath()
                if highlighted.contains(r.id) { ctx.fill(path, with: .color(Theme.motion.opacity(certain ? 0.28 : 0.12))) }
                ctx.stroke(path, with: .color(Theme.dim), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            }
            var walls = Path()
            for w in home.plan.walls { walls.move(to: at(w.a)); walls.addLine(to: at(w.b)) }
            ctx.stroke(walls, with: .color(Theme.dim), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            for r in home.plan.rooms {
                ctx.draw(Text(r.room.name).font(.system(size: min(label, 22), weight: .medium))
                    .foregroundStyle(highlighted.contains(r.id) ? Theme.motion : Theme.dim), at: at(r.centre))
            }
        }
    }
}

/// A dot with a name, drawn once and then only moved.
private struct Marker: View, Equatable {
    let name: String
    let isNameBelow: Bool
    @ScaledMetric(relativeTo: .caption) private var label = 13.0
    nonisolated static func == (a: Self, b: Self) -> Bool { a.name == b.name && a.isNameBelow == b.isNameBelow }

    var body: some View {
        Circle().fill(Theme.motion).stroke(Theme.ink, lineWidth: 2).frame(width: 14, height: 14)
            .overlay(alignment: isNameBelow ? .top : .bottom) {
                // Covers the room's name below it, so that both stay readable.
                Text(name).font(.system(size: min(label, 22), weight: .medium)).fixedSize().padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Theme.ink, in: RoundedRectangle(cornerRadius: 6))
                    .offset(y: isNameBelow ? 19 : -19)
            }
    }
}

/// Subjects are plain markers: from above no outline was measured.
private struct PlanMarkers: View {
    let home: HomePlan
    @ObservedObject var markers: Markers
    let moving: [UUID]

    var body: some View {
        GeometryReader { space in
            let at = home.mapping(space.size)
            ForEach(Array(markers.subjects.enumerated()), id: \.offset) { _, s in
                let p = at([s.position.x, s.position.z])
                Marker(name: s.subject.title, isNameBelow: p.y <= 34).equatable().position(p)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(L("Ev planı", "Floor plan"))
        .accessibilityValue(spoken)
    }

    private var spoken: String {
        let plan = home.plan
        var parts = plan.rooms.filter { moving.contains($0.id) }.map { "\($0.room.name): " + L("hareket", "movement") }
        parts += markers.subjects.map { s in
            [s.subject.title, plan.room(at: [s.position.x, s.position.z])?.name].compactMap(\.self).joined(separator: ", ")
        }
        return parts.isEmpty ? L("\(plan.rooms.count) oda. Yeri bilinen hareket yok.", "\(Words.count(plan.rooms.count, "room")). No movement with a known place.")
            : parts.joined(separator: ". ")
    }
}
