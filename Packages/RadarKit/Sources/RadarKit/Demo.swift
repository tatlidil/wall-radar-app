import Foundation
import simd

/// Scripted readings for demo mode. Everything it makes is marked `simulated`; a live FusionEngine refuses it.
/// The story repeats: quiet, a radio hint, steps in the living room, a cat seen by the camera, quiet, a blind wall sensor.
public struct DemoScript: Sendable {
    public static let length: TimeInterval = 80
    public static var salon: Room { Room(id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, name: L("Salon", "Living room")) }
    public static var kitchen: Room { Room(id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!, name: L("Mutfak", "Kitchen")) }
    public static var bedroom: Room { Room(id: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!, name: L("Yatak odası", "Bedroom")) }
    private static let catID = UUID(uuidString: "00000000-0000-4000-8000-0000000000C1")!

    public static func plan(at now: TimeInterval) -> FloorPlan {
        FloorPlan(rooms: [
            PlanRoom(room: salon, outline: [[0, 0], [5.2, 0], [5.2, 4.1], [0, 4.1]]),
            PlanRoom(room: kitchen, outline: [[5.2, 0], [8.4, 0], [8.4, 2.9], [5.2, 2.9]]),
            PlanRoom(room: bedroom, outline: [[5.2, 2.9], [8.4, 2.9], [8.4, 6.6], [3.6, 6.6], [3.6, 4.1], [5.2, 4.1]]),
        ], scannedAt: now - 3 * 86400, simulated: true)
    }

    /// Room of the story and the cat's walk through it.
    private let room: UUID
    private let from: SIMD2<Float>, to: SIMD2<Float>

    /// Plays in the first room of `plan`, or in the built-in home.
    public init(plan: FloorPlan = DemoScript.plan(at: 0)) {
        let stage = plan.rooms.first ?? Self.plan(at: 0).rooms[0]
        room = stage.id
        let c = stage.centre
        // Longest straight walk through the centre that stays inside, with some distance to the walls.
        func reach(_ d: SIMD2<Float>) -> Float {
            stride(from: Float(0), through: 6, by: 0.1).prefix { stage.contains(c + d * ($0 + 0.5)) }.last ?? 0
        }
        let best = (0..<12).map { i -> (SIMD2<Float>, Float) in
            let a = Float(i) * .pi / 12, d = SIMD2(cos(a), sin(a))
            return (d, min(reach(d), reach(-d)))
        }.max { $0.1 < $1.1 }!
        from = c - best.0 * best.1; to = c + best.0 * best.1
    }

    public func states(at t: TimeInterval) -> [SensorKind: SensorState] {
        let p = phase(t)
        return [.contact: (62..<72).contains(p) ? .paused(Phrase("Telefon yerinden oynadı.", "The phone was moved.")) : .running,
                .radio: .running, .camera: .running]
    }

    /// `now` is stamped on the values, `t` is the position in the story.
    public func evidence(at t: TimeInterval, now: TimeInterval) -> [Evidence] {
        let p = phase(t)
        // Smooth, repeatable wobble instead of random numbers, so screenshots do not change.
        func wobble(_ f: Double) -> Double { 0.04 * sin(t * f) + 0.03 * sin(t * f * 2.7 + 1) }
        var out: [Evidence] = []

        if !(62..<72).contains(p) {
            let steps = (24..<42).contains(p)
            out.append(Evidence(kind: .contact, time: now, motion: (steps ? 0.82 : 0.16) + wobble(3), confidence: 0.8,
                                detail: steps ? Phrase("Adıma benzer vuruşlar", "Beats like footsteps") : Phrase("Duvar sessiz", "The wall is quiet"), simulated: true))
        }
        let radio = (14..<44).contains(p)
        out.append(Evidence(kind: .radio, time: now, motion: (radio ? 0.66 : 0.2) + wobble(1.3), confidence: 0.5,
                            detail: radio ? Phrase("Sinyal dalgalanıyor", "The signal fluctuates") : Phrase("Sinyal düzgün", "The signal is steady"),
                            simulated: true))
        let cat = subjects(at: t, now: now).first
        out.append(Evidence(kind: .camera, time: now, motion: cat == nil ? 0.05 : 0.85, confidence: 0.85,
                            detail: cat == nil ? Phrase("Kamera kimseyi görmüyor", "The camera sees nobody") : Phrase("Kamera kedi görüyor", "The camera sees a cat"),
                            roomID: room, subject: cat?.subject, simulated: true))
        return out
    }

    public func subjects(at t: TimeInterval, now: TimeInterval) -> [TrackedSubject] {
        let p = phase(t)
        guard (30..<42).contains(p) else { return [] }
        let at = from + (to - from) * Float((p - 30) / 12)
        // No outline: the demo has no camera, so it may not show a body either.
        return [TrackedSubject(id: Self.catID, subject: .cat, position: [at.x, 0, at.y],
                               height: 0.3, outline: [], time: now, confidence: 0.85)]
    }

    private func phase(_ t: TimeInterval) -> TimeInterval {
        let r = t.truncatingRemainder(dividingBy: Self.length)
        return r < 0 ? r + Self.length : r
    }
}
