import Foundation
import RadarKit

/// Made-up home for demo mode, played through the real processing. Everything it gives is marked as simulated.
public final class RadioDemo {
    /// Names in the language of the moment, identifiers always the same.
    public static var book: RadioBook {
        func id(_ n: Int) -> UUID { UUID(uuidString: "00000000-0000-4000-8000-0000000000B\(n)")! }
        let salon = DemoScript.salon, kitchen = DemoScript.kitchen
        var b = RadioBook()
        b.adopt([salon, kitchen])
        b.save(RadioEmitter(id: id(1), advertisedName: "[TV] Demo", label: L("Televizyon", "TV"), roomID: salon.id))
        b.save(RadioEmitter(id: id(2), advertisedName: "Demo Speaker", label: L("Hoparlör", "Speaker"), roomID: kitchen.id))
        b.save(RadioEmitter(id: id(3), advertisedName: "Demo Bulb", label: L("Lamba", "Lamp"), roomID: salon.id))
        return b
    }
    private static let quietLead = 75.0

    private let pipeline = RadioPipeline(book: RadioDemo.book, demo: { RadioDemo.book })
    private var simulator: RadioSimulator
    private var time = 0.0

    /// The quiet minute is simulated in one go, so the demo starts with a reading. Takes tens of milliseconds: not on main.
    public init() {
        let ids = Self.book.emitters.map(\.id)
        let events = (0..<120).map { i -> RadioSimulator.Event in
            .body(start: Self.quietLead + 12 + Double(i) * 30, duration: 6, depth: 9, reach: i % 2 == 0 ? [1, 0.1, 0.5] : [0.1, 1, 0])
        }
        simulator = RadioSimulator(emitters: [
            .init(id: ids[0], channels: [-58, -61, -66], rate: 4),
            .init(id: ids[1], channels: [-67, -70, -69], rate: 3.5),
            .init(id: ids[2], channels: [-74, -79, -75], rate: 2, noise: 1),
        ], events: events, seed: 12)
        pipeline.start(now: 0, keepsBaseline: false)
        while time < Self.quietLead { _ = step(date: 0) }
    }

    public func step(date: TimeInterval) -> RadioUpdate {
        time += RadioPipeline.tickEvery
        for p in simulator.packets(until: time) { pipeline.ingest(RadioPacket(id: p.id, name: nil, rssi: p.rssi, time: p.time)) }
        return pipeline.tick(time, date: date)
    }
}
