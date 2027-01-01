import Foundation

/// Follows one echo: constant-velocity Kalman filter with M-of-N confirmation and a short coast.
struct RangeTracker {
    /// Seconds. r_measured = r + k * v: Doppler coupling minus the age of the measurement.
    var velocityCoupling: Double
    private(set) var range = 0.0
    /// Positive = receding (range grows). The public sign is the opposite.
    private(set) var rate = 0.0
    private var p00 = 0.0, p01 = 0.0, p11 = 0.0
    private(set) var alive = false
    private(set) var confirmed = false
    private var bornAt = 0.0, lastTime = 0.0, lastHit = 0.0
    private var hits: [Bool] = []
    private var nearest = 0.0, farthest = 0.0
    /// Metres between the nearest and the farthest point of this track.
    var span: Double { farthest - nearest }

    // A body is a spread of moving parts, so the strongest point wanders by a hand's width or two.
    private let measurementSigma = 0.12
    private let accelerationSigma = 1.5
    private let coastSeconds = 0.6

    init(velocityCoupling: Double) { self.velocityCoupling = velocityCoupling }

    var target: SonarTarget? {
        guard confirmed else { return nil }
        return SonarTarget(range: max(range, 0), speed: lastHit - bornAt >= 0.8 ? -rate : nil)
    }

    func predicted(at time: Double) -> Double? {
        alive ? range + (rate * (time - lastTime)) + velocityCoupling * rate : nil
    }

    func gate(at time: Double) -> Double { 0.45 + 1.5 * min(time - lastHit, coastSeconds) }

    mutating func reset() { alive = false; confirmed = false; hits.removeAll() }

    mutating func update(time: Double, measured: Double?) {
        if alive {
            let dt = max(time - lastTime, 0)
            range += rate * dt
            let q = accelerationSigma * accelerationSigma
            p00 += 2 * dt * p01 + dt * dt * p11 + q * dt * dt * dt * dt / 4
            p01 += dt * p11 + q * dt * dt * dt / 2
            p11 += q * dt * dt
        }
        lastTime = time

        if alive, let z = measured, let expected = predicted(at: time), abs(z - expected) <= gate(at: time) {
            let k = velocityCoupling
            let s = p00 + 2 * k * p01 + k * k * p11 + measurementSigma * measurementSigma
            let g0 = (p00 + k * p01) / s, g1 = (p01 + k * p11) / s
            let innovation = z - expected
            range += g0 * innovation; rate += g1 * innovation
            let a = p00, b = p01, c = p11
            p00 = a - g0 * (a + k * b); p01 = b - g0 * (b + k * c); p11 = c - g1 * (b + k * c)
            rate = min(max(rate, -4), 4)
            nearest = min(nearest, range); farthest = max(farthest, range)
            lastHit = time; note(true)
        } else if alive {
            note(false)
            if time - lastHit > coastSeconds || (!confirmed && hits.filter { !$0 }.count > 3) { reset() }
        }
        if !alive, let z = measured {
            alive = true; confirmed = false; hits = [true]
            nearest = z; farthest = z
            range = z; rate = 0; bornAt = time; lastHit = time
            p00 = measurementSigma * measurementSigma; p01 = 0; p11 = 1
        }
    }

    private mutating func note(_ hit: Bool) {
        hits.append(hit)
        if hits.count > 8 { hits.removeFirst() }
        if hits.filter({ $0 }).count >= 6 { confirmed = true }
    }
}
