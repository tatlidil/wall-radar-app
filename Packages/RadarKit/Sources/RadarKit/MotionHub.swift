import Foundation
import os
import simd
#if os(iOS)
import CoreMotion
#endif

/// One reading of the phone's motion sensors.
public struct MotionSample: Sendable, Equatable {
    /// Seconds since boot without sleep: `ProcessInfo.systemUptime`, the clock of Core Motion and of audio host times.
    public var time: TimeInterval
    /// g
    public var gravity: SIMD3<Double>
    /// g, without gravity
    public var userAcceleration: SIMD3<Double>
    /// rad/s
    public var rotationRate: SIMD3<Double>
    public init(time: TimeInterval, gravity: SIMD3<Double>, userAcceleration: SIMD3<Double>, rotationRate: SIMD3<Double>) {
        self.time = time; self.gravity = gravity; self.userAcceleration = userAcceleration; self.rotationRate = rotationRate
    }
}

/// Samples come as long as this is held. After `cancel()` no new call of the handler begins; one that is running may finish.
public final class MotionSubscription: @unchecked Sendable {
    private let end: OSAllocatedUnfairLock<(@Sendable () -> Void)?>
    fileprivate init(_ end: @escaping @Sendable () -> Void) { self.end = .init(initialState: end) }
    public func cancel() { end.withLock { e in defer { e = nil }; return e }?() }
    deinit { cancel() }
}

/// What the hub needs from the hardware. Called on one serial queue; samples may arrive on any.
protocol MotionSource: AnyObject, Sendable {
    var problem: Phrase? { get }
    var needsPermission: Bool { get }
    func start(rate: Double, _ handler: @escaping @Sendable (MotionSample) -> Void)
    func change(rate: Double)
    func stop()
}

/// The app's only motion manager: Apple asks for one per app, because a second one changes the first one's rate.
/// Runs at the highest rate anybody wants and only while somebody listens. Usable from any thread.
public final class MotionHub: @unchecked Sendable {
    /// Core Motion gives an app no more than this without a special permission.
    public static let highestRate = 100.0

    private final class Listener: @unchecked Sendable {
        let queue: OperationQueue, handler: @Sendable (MotionSample) -> Void
        let isActive = OSAllocatedUnfairLock(initialState: true)
        init(_ queue: OperationQueue, _ handler: @escaping @Sendable (MotionSample) -> Void) { self.queue = queue; self.handler = handler }
    }
    private struct State {
        var listeners: [Int: (listener: Listener, pace: Pace)] = [:]
        var nextID = 0
        var lastSample = -TimeInterval.infinity
        var watchdog: Watchdog
        var rate: Double? { listeners.values.map(\.pace.rate).max() }
    }

    private let source: any MotionSource
    private let clock: @Sendable () -> TimeInterval
    private let checkEvery: TimeInterval
    private let state: OSAllocatedUnfairLock<State>
    private let control = DispatchQueue(label: "duvar.motion.control", qos: .userInitiated)
    // control queue
    private var running: Double?
    private var timer: DispatchSourceTimer?

    init(source: any MotionSource, patience: TimeInterval = 3, checkEvery: TimeInterval = 1,
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.source = source; self.clock = clock; self.checkEvery = checkEvery
        state = .init(initialState: State(watchdog: Watchdog(patience: patience)))
    }

    /// Why no motion can be measured at all: no permission, or no such sensor. nil also while nobody has asked yet.
    public var problem: Phrase? { source.problem }
    /// `problem` is one that the user can put right in Settings.
    public var needsPermission: Bool { source.needsPermission }

    /// Samples have arrived within the last second. Without them, nobody may claim that the phone rests.
    public var isDelivering: Bool { clock() - state.withLock { $0.lastSample } < 1 }

    /// - Parameters:
    ///   - rate: samples a second, at most 100. A slower listener gets evenly picked ones.
    ///   - queue: must be serial, or the samples lose their order.
    public func subscribe(rate: Double, queue: OperationQueue, _ handler: @escaping @Sendable (MotionSample) -> Void) -> MotionSubscription {
        let listener = Listener(queue, handler)
        let id = state.withLock { s in
            s.nextID += 1
            s.listeners[s.nextID] = (listener, Pace(rate: min(max(rate, 1), Self.highestRate)))
            return s.nextID
        }
        control.async { self.adjust() }
        return MotionSubscription { [weak self] in
            listener.isActive.withLock { $0 = false }
            guard let self else { return }
            self.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
            self.control.async { self.adjust() }
        }
    }

    // MARK: control queue

    private func adjust() {
        let wanted = state.withLock { $0.rate }
        guard wanted != running else { return }
        if let wanted {
            if running == nil { open(wanted) } else { source.change(rate: wanted) }
        } else {
            timer?.cancel(); timer = nil
            source.stop()
        }
        running = wanted
    }

    private func open(_ rate: Double) {
        let now = clock()
        state.withLock { $0.watchdog.started(at: now) }
        source.start(rate: rate) { [weak self] in self?.received($0) }
        let t = DispatchSource.makeTimerSource(queue: control)
        t.schedule(deadline: .now() + checkEvery, repeating: checkEvery, leeway: .milliseconds(Int(checkEvery * 200)))
        t.setEventHandler { [weak self] in self?.check() }
        timer = t
        t.resume()
    }

    private func check() {
        let now = clock()
        // Without permission or sensor a restart changes nothing.
        guard let running, source.problem == nil, state.withLock({ $0.watchdog.wantsRestart(at: now) }) else { return }
        source.stop()
        source.start(rate: running) { [weak self] in self?.received($0) }
    }

    // MARK: Samples

    private func received(_ sample: MotionSample) {
        let now = clock()
        let due = state.withLock { s in
            s.lastSample = now
            s.watchdog.fed(at: now)
            let spacing = 1 / (s.rate ?? Self.highestRate)
            return s.listeners.keys.compactMap { id in s.listeners[id]?.pace.takes(sample.time, spacing: spacing) == true ? s.listeners[id]?.listener : nil }
        }
        for l in due {
            l.queue.addOperation { if l.isActive.withLock({ $0 }) { l.handler(sample) } }
        }
    }
}

/// Picks evenly spaced samples out of a faster stream.
struct Pace: Sendable {
    let rate: Double
    private var next = -TimeInterval.infinity
    init(rate: Double) { self.rate = rate }

    /// - Parameter spacing: seconds between two samples of the stream.
    mutating func takes(_ time: TimeInterval, spacing: TimeInterval) -> Bool {
        let step = 1 / rate
        // The stream is no faster than wanted: everything counts.
        guard step > spacing * 1.05 else { return true }
        guard time >= next - spacing / 2 else {
            // Far in the past: the clock of the samples started over.
            if next - time > 2 * step { next = time + step; return true }
            return false
        }
        // After a hole, do not make up for what is missing.
        next = (time - next > step ? time : next) + step
        return true
    }
}

/// Decides when silence has lasted too long. 3 s, then 6, 12, 24, 48, 60 while nothing comes back.
struct Watchdog: Sendable {
    let patience: TimeInterval
    private var pause: TimeInterval
    private var since = -TimeInterval.infinity
    init(patience: TimeInterval) { self.patience = patience; pause = patience }

    mutating func started(at now: TimeInterval) { since = now; pause = patience }
    mutating func fed(at now: TimeInterval) { since = now; pause = patience }
    mutating func wantsRestart(at now: TimeInterval) -> Bool {
        guard now - since >= pause else { return false }
        since = now; pause = min(pause * 2, patience * 20)
        return true
    }
}

#if os(iOS)
public extension MotionHub {
    static let shared = MotionHub(source: PhoneMotionSource())
}

private final class PhoneMotionSource: MotionSource, @unchecked Sendable {
    private let manager = CMMotionManager()
    /// Core Motion cancels everything in this queue when it stops, so nobody else may use it.
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1; q.qualityOfService = .userInitiated
        return q
    }()

    var needsPermission: Bool {
        // The permission for motion data exists from iOS 27.2 on.
        guard #available(iOS 27.2, *) else { return false }
        return [.denied, .restricted].contains(CMMotionManager.authorizationStatus)
    }
    var problem: Phrase? {
        if needsPermission { return Phrase("Hareket izni kapalı. Ayarlar’dan Duvar için aç.", "Motion access is off. Turn it on for Duvar in Settings.") }
        return manager.isDeviceMotionAvailable ? nil : Phrase("Bu cihazda ivmeölçer okunamıyor.", "The motion sensor of this device cannot be read.")
    }

    func start(rate: Double, _ handler: @escaping @Sendable (MotionSample) -> Void) {
        manager.deviceMotionUpdateInterval = 1 / rate
        // An error comes without a sample; the watchdog then starts it again.
        manager.startDeviceMotionUpdates(to: queue) { m, _ in
            guard let m else { return }
            let g = m.gravity, a = m.userAcceleration, r = m.rotationRate
            handler(MotionSample(time: m.timestamp, gravity: [g.x, g.y, g.z], userAcceleration: [a.x, a.y, a.z], rotationRate: [r.x, r.y, r.z]))
        }
    }
    func change(rate: Double) { manager.deviceMotionUpdateInterval = 1 / rate }
    func stop() { manager.stopDeviceMotionUpdates() }
}
#endif
