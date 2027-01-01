import Foundation
import Combine
import simd

/// Where a reading comes from. Every reading on screen must name its source.
public enum SensorKind: String, Codable, Sendable, CaseIterable {
    /// Phone resting against the wall: accelerometer + low-frequency microphone band.
    case contact
    /// Bluetooth signal strength of devices that already sit in the home.
    case radio
    /// Near-ultrasonic chirps from the phone's own speaker. Same room or an open door only.
    case sonar
    /// A second phone's camera in the room.
    case camera
    /// LiDAR scan made earlier. Geometry, never live.
    case xray
}

public enum SensorState: Equatable, Sendable {
    case idle
    /// Learning what "quiet" looks like. 0...1
    case calibrating(Double)
    case running
    /// Temporarily blind, with a user-facing reason ("Telefon hareket ediyor").
    case paused(Phrase)
    /// Cannot work on this device or without a permission. User-facing reason.
    case unavailable(Phrase)
}

/// One honest statement from one sensor. Never invent values: leave a field nil if it was not measured.
public struct Evidence: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var kind: SensorKind
    /// Seconds since reference date.
    public var time: TimeInterval
    /// How far above this sensor's own quiet baseline, 0...1. 0.5 is the sensor's detection threshold.
    public var motion: Double
    /// How much this reading deserves to count, 0...1 (calibration age, number of links, SNR).
    public var confidence: Double
    /// False when the sensor has something to say but could not measure movement (a camera sees a cat but cannot
    /// place it). `motion` then carries no meaning and must count neither as movement nor as quiet.
    public var motionMeasured: Bool
    /// How much a QUIET reading deserves to count when that differs from `confidence`: a wall that shakes more than
    /// at calibration still shows strong steps, but its silence proves little. nil = same as `confidence`.
    public var quietConfidence: Double?
    /// The confidence a strong movement would get from this sensor now, when that is more than `confidence`: on a shaking
    /// wall nothing is felt with little confidence, but a strong step still counts in full. nil = same as `confidence`.
    public var possibleConfidence: Double?
    /// One single knock and nothing around it: a dropped spoon, a slammed door. A hint however strong it was, never
    /// enough for a certain result by itself. The next beat of the same walk sends false.
    public var isLone: Bool
    /// Short explanation, e.g. "3 adım, ritim 1,9 Hz".
    public var detail: Phrase
    public var roomID: UUID?
    /// Measured distance from the phone in metres. Sonar only.
    public var range: Double?
    /// Metres per second, positive = approaching. Sonar only.
    public var speed: Double?
    /// Seen by a camera, or a cat or dog recognised by its own voice in the contact microphone.
    /// Never inferred from vibration, radio or sonar, and a sound never names a person.
    public var subject: Subject?
    /// True when the value comes from a simulator. The UI must show the demo banner.
    public var simulated: Bool

    public init(kind: SensorKind, time: TimeInterval, motion: Double, confidence: Double, detail: Phrase,
                roomID: UUID? = nil, range: Double? = nil, speed: Double? = nil,
                subject: Subject? = nil, simulated: Bool = false,
                motionMeasured: Bool = true, quietConfidence: Double? = nil, possibleConfidence: Double? = nil,
                isLone: Bool = false) {
        self.id = UUID(); self.kind = kind; self.time = time
        self.motion = min(max(motion, 0), 1); self.confidence = min(max(confidence, 0), 1)
        self.detail = detail; self.roomID = roomID; self.range = range; self.speed = speed
        self.subject = subject; self.simulated = simulated
        self.motionMeasured = motionMeasured; self.quietConfidence = quietConfidence.map { min(max($0, 0), 1) }
        self.possibleConfidence = possibleConfidence.map { min(max($0, 0), 1) }
        self.isLone = isLone
    }
}

public enum Subject: String, Codable, Sendable, CaseIterable {
    case person, cat, dog
    public var title: String { switch self { case .person: L("İnsan", "Person"); case .cat: L("Kedi", "Cat"); case .dog: L("Köpek", "Dog") } }
}

/// A live app-side sensor. Engines own hardware; algorithms live in the *Core targets.
@MainActor public protocol SensorEngine: ObservableObject {
    var kind: SensorKind { get }
    var state: SensorState { get }
    /// What the user switched on: true from `start()` to `stop()`, also while paused or unavailable for now (Bluetooth off,
    /// app in the background, no permission yet). `state` says what works, this says what to bring back.
    var isWanted: Bool { get }
    /// Main thread, at most about 10 per second.
    var evidence: AnyPublisher<Evidence, Never> { get }
    func start()
    func stop()
}

/// Seconds that only go forward, also while the phone sleeps. For everything that measures how long something lasted;
/// the calendar time can be set back by the user or the network. Not the clock of `MotionSample.time`.
public enum Uptime {
    public static var now: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
}

public struct Room: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public init(id: UUID = UUID(), name: String) { self.id = id; self.name = name }
}

/// A subject located by a camera node, in the shared AR world frame (metres, y up).
public struct TrackedSubject: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var subject: Subject
    /// Point on the floor.
    public var position: SIMD3<Float>
    public var height: Float
    /// Outline from person/animal segmentation, normalised to the subject's own box, origin bottom-centre,
    /// x in -0.5...0.5, y in 0...1. Empty when not measured; then draw a plain marker, never a made-up body.
    public var outline: [SIMD2<Float>]
    /// Heights above the floor, in metres, that outline y = 0 and y = 1 stand for. Only the part between them was
    /// seen: a person behind a sofa has outlineBottom 0.8, and nothing may be drawn below it.
    public var outlineBottom: Float
    public var outlineTop: Float
    public var time: TimeInterval
    public var confidence: Float
    public init(id: UUID = UUID(), subject: Subject, position: SIMD3<Float>, height: Float,
                outline: [SIMD2<Float>], time: TimeInterval, confidence: Float,
                outlineBottom: Float = 0, outlineTop: Float? = nil) {
        self.id = id; self.subject = subject; self.position = position; self.height = height
        self.outline = outline; self.time = time; self.confidence = confidence
        self.outlineBottom = outlineBottom; self.outlineTop = outlineTop ?? height
    }
}
