import Foundation
import Combine
import RadarKit
import simd

// Whatever changes while the user watches has its own small object, so that only the views that show it are drawn again.

/// The fused reading. Published only when something a viewer can see has changed.
@MainActor final class LiveReading: ObservableObject {
    struct Picture: Equatable {
        var reading: FusedReading
        /// nil when no sensor can tell.
        var place: Place?
    }
    @Published private(set) var picture = Picture(reading: .none(at: Date.now.timeIntervalSinceReferenceDate))
    func show(_ p: Picture) {
        guard p.place != picture.place || !p.reading.looksSame(as: picture.reading) else { return }
        picture = p
    }
}

/// What the engines say about themselves. Learning counts in whole percent.
@MainActor final class EngineStates: ObservableObject {
    @Published private(set) var all: [SensorKind: SensorState] = [:]
    func set(_ kind: SensorKind, _ state: SensorState) {
        if case .calibrating(let a) = all[kind], case .calibrating(let b) = state, Words.percent(a) == Words.percent(b) { return }
        if all[kind] != state { all[kind] = state }
    }
}

/// Who the room phone sees, in the scan's frame; up to ten times a second. Only the markers on the plan look at it.
@MainActor final class Markers: ObservableObject {
    @Published private(set) var subjects: [TrackedSubject] = []
    func show(_ s: [TrackedSubject]) { if s != subjects { subjects = s } }
}

/// Where a movement is.
enum Place: Equatable {
    /// Rooms a camera looks into.
    case rooms([String])
    /// Radio alone: the signal between this phone and a device in that room wavered, somewhere on its way.
    case path([String])

    var text: String {
        switch self {
        case .rooms(let names): Words.list(names)
        case .path(let names): L("Sinyal yolu: \(Words.list(names))", "Signal path: \(Words.list(names))")
        }
    }
}

extension FusedReading {
    /// Rooms named by a sensor that is in them and sees movement now. Radio's rooms are left out: they are where a device stands.
    var watchedRooms: [UUID] {
        let named = Set(sensors.filter { $0.kind != .radio && agreeing.contains($0.kind) }.compactMap(\.roomID))
        return roomIDs.filter(named.contains)
    }
    /// The same reading without rooms that only a signal path points to.
    var withoutPaths: FusedReading { var r = self; r.roomIDs = watchedRooms; return r }
}

/// A scanned home, turned so that its walls run along the screen. Made once per scan.
struct HomePlan: Equatable {
    let plan: FloorPlan
    let angle: Float
    let low: SIMD2<Float>, high: SIMD2<Float>
    init(_ plan: FloorPlan) {
        self.plan = plan
        angle = plan.screenRotation()
        (low, high) = plan.bounds(rotatedBy: angle)
    }
    static func == (a: Self, b: Self) -> Bool { a.plan == b.plan }

    /// From the scan's floor to a drawing of this size.
    func mapping(_ size: CGSize) -> (SIMD2<Float>) -> CGPoint {
        let span = simd_max(high - low, SIMD2(repeating: 0.1)), inset: CGFloat = 6
        let k = min((size.width - 2 * inset) / CGFloat(span.x), (size.height - 2 * inset) / CGFloat(span.y))
        let dx = (size.width - CGFloat(span.x) * k) / 2, dy = (size.height - CGFloat(span.y) * k) / 2
        return { p in
            let q = FloorPlan.rotate(p, angle) - low
            return CGPoint(x: dx + CGFloat(q.x) * k, y: dy + CGFloat(q.y) * k)
        }
    }
}
