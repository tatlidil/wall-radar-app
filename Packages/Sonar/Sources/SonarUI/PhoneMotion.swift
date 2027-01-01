#if os(iOS)
import CoreMotion
import Foundation
import os
import RadarKit
import SonarCore

/// Tells when the phone itself is being moved. Callbacks arrive off the main thread.
final class PhoneMotion: @unchecked Sendable {
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let monitor = OSAllocatedUnfairLock<StillnessMonitor?>(initialState: nil)
    private var subscription: MotionSubscription?

    /// The permission exists from iOS 27.2 on. Asks the class, makes no second motion manager.
    static var isDenied: Bool {
        guard #available(iOS 27.2, *) else { return false }
        return switch CMMotionManager.authorizationStatus { case .denied, .restricted: true; default: false }
    }

    /// Whether samples keep arriving, so that "still" is a measurement. False without a sensor or without permission.
    var isReporting: Bool {
        MotionHub.shared.problem == nil && monitor.withLock { $0?.isKnown(at: ProcessInfo.processInfo.systemUptime) ?? false }
    }

    func start(_ onChange: @escaping @Sendable (Bool) -> Void) {
        monitor.withLock { $0 = StillnessMonitor(startedAt: ProcessInfo.processInfo.systemUptime) }
        subscription = MotionHub.shared.subscribe(rate: 50, queue: queue) { [monitor] m in
            let acceleration = (m.userAcceleration * m.userAcceleration).sum().squareRoot(), rotation = (m.rotationRate * m.rotationRate).sum().squareRoot()
            if let moving = monitor.withLock({ $0?.sample(time: m.time, acceleration: acceleration, rotation: rotation) }) { onChange(moving) }
        }
    }

    func stop() {
        subscription = nil
        monitor.withLock { $0 = nil }
    }
}
#endif
