import Foundation

/// Synthetic home for tests and demo mode. Everything it produces must be labelled as simulated on screen.
public struct RadioSimulator: Sendable {
    public struct Emitter: Sendable {
        public var id: UUID
        /// Quiet level on channels 37, 38, 39 (dBm).
        public var channels: [Double]
        /// Packets per second that reach the phone.
        public var rate: Double
        public var noise: Double
        public init(id: UUID = UUID(), channels: [Double], rate: Double = 3, noise: Double = 0.8) {
            self.id = id; self.channels = channels; self.rate = rate; self.noise = noise
        }
    }

    public enum Event: Sendable {
        /// Somebody moves between `start` and `start + duration`. `depth` is the size in dB, `reach` how strongly each
        /// emitter's path feels it (missing index = 0).
        case body(start: Double, duration: Double, depth: Double, reach: [Double])
        /// Busy 2.4 GHz band: packets lost on every link, some of the rest garbled.
        case interference(start: Double, duration: Double, loss: Double, garbled: Double)
        case leaves(emitter: Int, at: Double)
        /// Emitter (or furniture) moved: every channel gets a new steady level.
        case step(emitter: Int, at: Double, change: [Double])
        /// Phone moved: all links change.
        case phoneMoved(at: Double, change: [Double])
        case drift(perHour: Double)
        /// Nothing received at all.
        case gap(start: Double, duration: Double)
        /// The phone's scan listens to channels 37, 38, 39 for other shares of the time (sum 1). Nobody moves.
        case scan(at: Double, shares: [Double])
    }

    public struct Packet: Sendable { public var id: UUID; public var rssi: Int; public var time: Double }

    public let emitters: [Emitter]
    public var events: [Event]
    private var rng: SplitMix
    private var nextTime: [Double]
    private var slow: [Double]
    private var bodyState: [[Double]]
    private var lastBody: [Double]

    public init(emitters: [Emitter], events: [Event] = [], seed: UInt64) {
        self.emitters = emitters; self.events = events
        rng = SplitMix(state: seed)
        slow = emitters.map { _ in 0 }
        nextTime = []
        bodyState = emitters.map { _ in [0, 0, 0, 0] }
        lastBody = emitters.map { _ in 0 }
        nextTime = emitters.map { _ in rng.uniform() }
    }

    /// All packets up to `end`, in time order. Call with increasing times.
    public mutating func packets(until end: Double) -> [Packet] {
        var out: [Packet] = []
        for i in emitters.indices {
            while nextTime[i] < end {
                if let p = packet(i, at: nextTime[i]) { out.append(p) }
                // Advertising interval with its random delay, plus packets the phone's scan window misses.
                let e = emitters[i]
                nextTime[i] += (0.5 / e.rate) * (0.9 + 0.2 * rng.uniform())
                while rng.uniform() < 0.5 { nextTime[i] += (0.5 / e.rate) * (0.9 + 0.2 * rng.uniform()) }
            }
        }
        return out.sorted { $0.time < $1.time }
    }

    private mutating func packet(_ i: Int, at t: Double) -> Packet? {
        let e = emitters[i]
        // The phone listens on one channel at a time, so neighbouring packets often share a channel.
        let any = rng.uniform() < 0.3 ? rng.uniform() : nil
        var channel = any.map { Int($0 * 3) % 3 } ?? Int(t / 0.35) % 3
        for case let .scan(at, shares) in events where t >= at {
            let turn = any ?? (t / 1.05).truncatingRemainder(dividingBy: 1)
            channel = turn < shares[0] ? 0 : turn < shares[0] + shares[1] ? 1 : 2
        }
        slow[i] = slow[i] * 0.98 + 0.08 * rng.normal()          // correlated receiver wobble, about 0.4 dB rms
        var x = e.channels[channel] + slow[i] + e.noise * rng.normal()
        if rng.uniform() < 0.004 { x += (rng.uniform() < 0.7 ? -1 : 1) * (6 + 8 * rng.uniform()) }

        // Body: a common shadow plus a separate multipath term per channel, both wandering with walking speed.
        let dt = min(t - lastBody[i], 5); lastBody[i] = t
        let keep = exp(-dt / 0.9), kick = (1 - keep * keep).squareRoot()
        for k in 0..<4 { bodyState[i][k] = bodyState[i][k] * keep + kick * rng.normal() }

        for ev in events {
            switch ev {
            case let .body(start, duration, depth, reach):
                guard i < reach.count, t >= start, t < start + duration else { continue }
                let ramp = min(1, min(t - start, start + duration - t) / 0.4)
                x += depth * reach[i] * ramp * (-0.7 + 0.35 * bodyState[i][3] + 0.5 * bodyState[i][channel])
            case let .interference(start, duration, loss, garbled):
                guard t >= start, t < start + duration else { continue }
                if rng.uniform() < loss { return nil }
                if rng.uniform() < garbled { x += (rng.uniform() - 0.6) * 16 }
            case let .leaves(emitter, at): if emitter == i, t >= at { return nil }
            case let .step(emitter, at, change): if emitter == i, t >= at { x += change[channel] }
            case let .phoneMoved(at, change): if t >= at { x += change[(channel + i) % 3] }
            case let .drift(perHour): x += perHour * t / 3600
            case let .gap(start, duration): if t >= start, t < start + duration { return nil }
            case .scan: break
            }
        }
        let rssi = rng.uniform() < 0.01 ? 127 : Int(x.rounded())
        return x < -100 ? nil : Packet(id: e.id, rssi: rssi, time: t)
    }
}

struct SplitMix: Sendable {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func normal() -> Double { (-2 * log(max(uniform(), 1e-12))).squareRoot() * cos(2 * .pi * uniform()) }
}
