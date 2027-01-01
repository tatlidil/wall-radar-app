import Foundation
import RadarKit

public struct RadioPacket: Sendable {
    public var id: UUID
    public var name: String?
    public var rssi: Int
    /// `ProcessInfo.systemUptime`, the clock of the motion samples.
    public var time: TimeInterval
    public init(id: UUID, name: String?, rssi: Int, time: TimeInterval) { self.id = id; self.name = name; self.rssi = rssi; self.time = time }
}

/// One device in the list, in the steps a reader can tell apart. Equal rows need no redraw.
public struct RadioRow: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var status: LinkStatus
    public var isMeasured: Bool
    public var isMoving: Bool
    public var levelChanged: Bool
    /// dBm, nil when not heard lately.
    public var level: Int?
    /// Seconds without a signal, whole minutes from the first minute on.
    public var silence: TimeInterval?
    /// Counts, or is about to.
    public var isGood: Bool { [.active, .learning, .checking].contains(status) }

    init(_ l: LinkReading, now: TimeInterval, level: Int? = nil) {
        id = l.id; status = l.status; levelChanged = l.levelChanged; self.level = level
        isMeasured = l.disturbance != nil
        isMoving = l.status == .active && (l.disturbance ?? 0) >= 0.5
        silence = l.status == .missing ? l.lastHeard.map { let s = max(now - $0, 1).rounded(.down); return s < 60 ? s : (s / 60).rounded(.down) * 60 } : nil
    }
}

/// Everything the texts of the screen say.
public struct RadioFace: Sendable, Equatable {
    public var phase: RadioPhase
    public var detected = false
    public var linksUsed = 0
    public var strongest: UUID?
    public var changed: UUID?
    /// Whole minutes the present movement has lasted.
    public var minutes = 0
    public var rows: [RadioRow] = []
    /// "Bu yine Salon hoparlörü mü?"
    public var question: Renewal?
    public init(phase: RadioPhase) { self.phase = phase }
}

/// The last minute as lines, 0.5 = threshold, `RadioPipeline.tracePerSecond` values a second. Nil = not measured.
public struct RadioTraces: Sendable, Equatable {
    public static let kept = 150
    public var all: [Double?] = []
    public var links: [UUID: [Double?]] = [:]
    public init() {}
}

/// What one tick has to tell. Nil parts are left as they were.
public struct RadioUpdate: Sendable {
    /// Nil when only the picker listens.
    public var state: SensorState?
    public var evidence: Evidence?
    public var face: RadioFace?
    public var traces: RadioTraces?
    public var candidates: [RadioCandidate]?
    /// Recognised for certain under its new identifier: write it into the book and hand that back with `setBook`.
    public var renewal: Renewal?
}

/// Everything between the radio hardware and the screen: packets and phone motion in, finished values out.
/// Not thread safe; use it from one queue. All times are `ProcessInfo.systemUptime`.
public final class RadioPipeline {
    /// How often to call `tick`.
    public static let tickEvery: TimeInterval = 0.2
    public static let tracePerSecond = 2.5

    public private(set) var isMeasuring = false
    public private(set) var isPicking = false
    private let detector: RadioDetector
    private let demo: (@Sendable () -> RadioBook)?
    private var stored: RadioBook
    private var book: RadioBook { demo?() ?? stored }
    private var watch = IdentityWatch()
    private var question: Renewal?
    private var candidates = CandidateList()
    private var gate = StillnessGate()
    private var lastMotion: TimeInterval = -.infinity
    private var startedAt: TimeInterval = 0
    /// Last time at least one link was usable, to tell a short lull from "nothing left to measure with".
    private var usableAt: TimeInterval = 0
    private var traces = RadioTraces()
    private var levels: [UUID: Int] = [:]
    private var turn = 0

    /// - Parameter demo: the made-up home, asked again each time so that its names follow the language. All evidence is then simulated.
    public init(book: RadioBook, config: RadioConfig = .init(), demo: (@Sendable () -> RadioBook)? = nil) {
        stored = book; self.demo = demo
        detector = RadioDetector(config: config)
        setBook(demo?() ?? book)
    }

    // MARK: Control

    /// - Parameter renewal: the change of identifier that this book already contains.
    public func setBook(_ b: RadioBook, renewal: Renewal? = nil, now: TimeInterval = 0) {
        stored = b
        if let r = renewal {
            detector.replace(r.old, with: r.new, time: now)
            traces.links[r.new] = traces.links.removeValue(forKey: r.old)
        }
        detector.setEmitters(b.emitters.map(\.id))
        watch.setOwn(b.emitters)
        traces.links = traces.links.filter { b.emitter($0.key) != nil }
        if let q = question, b.emitter(q.old) == nil { question = nil }
    }

    /// Measuring begins, or goes on after a break.
    /// - Parameter keepsBaseline: the old quiet recording is still worth a try.
    public func start(now: TimeInterval, keepsBaseline: Bool) {
        if keepsBaseline { detector.interrupted() } else { detector.recalibrate() }
        isMeasuring = true
        gate = StillnessGate(); lastMotion = -.infinity
        startedAt = now; usableAt = now
        if demo == nil { detector.phone(still: false, time: now) }
        watch.restart(); question = nil
        traces = RadioTraces(); levels = [:]
    }

    public func stop() {
        isMeasuring = false; question = nil
        detector.interrupted()
    }

    public func recalibrate() { detector.recalibrate() }

    /// Names of rotating devices are kept in memory from one opening of the picker to the next.
    public func pick(_ on: Bool) {
        guard on != isPicking else { return }
        isPicking = on
        candidates = CandidateList(rotating: candidates.rotating.union(stored.emitters.filter { $0.renewals > 0 }.map(\.advertisedName)))
    }

    /// "Hayır, bu başka bir cihaz."
    public func refuse(_ r: Renewal) { watch.refuse(r.old); if question == r { question = nil } }

    // MARK: Input

    /// - Parameter acceleration: with gravity, in g.
    public func motion(_ acceleration: SIMD3<Double>, time: TimeInterval) {
        guard isMeasuring else { return }
        lastMotion = time
        gate.add(acceleration, time: time)
        detector.phone(still: gate.isStill, time: time)
    }

    public func ingest(_ p: RadioPacket) {
        if isPicking { candidates.ingest(id: p.id, name: p.name, rssi: p.rssi, time: p.time) }
        guard isMeasuring else { return }
        detector.ingest(id: p.id, rssi: p.rssi, time: p.time)
        watch.ingest(id: p.id, name: p.name, rssi: p.rssi, time: p.time)
    }

    // MARK: Tick

    /// - Parameters:
    ///   - date: seconds since reference date, stamped on the evidence.
    ///   - motionProblem: why the phone's own movement cannot be measured at all.
    public func tick(_ now: TimeInterval, date: TimeInterval, motionProblem: Phrase? = nil) -> RadioUpdate {
        turn += 1
        var out = RadioUpdate()
        if isPicking, turn % 5 == 0 { out.candidates = candidates.list(now: now) }
        guard isMeasuring else { return out }

        // Two seconds of patience for the first sample, but none when it cannot come. Silence is never read as "still".
        if demo == nil, motionProblem != nil || now - max(lastMotion, startedAt) > 2 { detector.phone(still: nil, time: now) }
        if demo == nil, turn % 5 == 0 { lookForRenewals(now, &out) }

        var r = detector.tick(now)
        switch r.phase {
        case .phoneMoving where now - startedAt < 1.5: r.phase = .settling
        case .running where r.linksUsed == 0:
            if now - usableAt > 10 { r.phase = r.links.contains { $0.status == .checking } ? .verifying : .nothingUsable }
        default: usableAt = now
        }

        out.state = state(r, motionProblem)
        if turn % 2 == 0 {
            out.face = face(r, now)
            func add(_ v: Double?, to line: inout [Double?]) { line.append(v); if line.count > RadioTraces.kept { line.removeFirst() } }
            add(r.phase == .running && r.linksUsed > 0 ? r.motion : nil, to: &traces.all)
            for l in r.links { add(l.disturbance, to: &traces.links[l.id, default: []]) }
            out.traces = traces
        }
        // With no usable link there is no statement, not even "quiet".
        if r.phase == .running, r.linksUsed > 0 {
            out.evidence = Evidence(kind: .radio, time: date, motion: r.motion, confidence: r.confidence,
                                    detail: Phrase { RadioWording.detail(r, book: book) },
                                    roomID: r.detected ? book.emitter(r.strongest)?.roomID : nil, simulated: demo != nil)
        }
        return out
    }

    private func lookForRenewals(_ now: TimeInterval, _ out: inout RadioUpdate) {
        switch watch.check(now) {
        case .same(let r): out.renewal = r; question = nil
        // The level wanders; the question stays the same.
        case .ask(let r): if question?.old != r.old || question?.new != r.new { question = r }
        case nil: question = nil
        }
    }

    private func state(_ r: RadioReading, _ motionProblem: Phrase?) -> SensorState {
        if r.phase == .phoneUnknown, let motionProblem { return .unavailable(motionProblem) }
        if case .calibrating(let p, _) = r.phase { return .calibrating((p * 100).rounded() / 100) }
        guard RadioWording.pause(r.phase) != nil else { return .running }
        if r.phase == .noSignal || r.phase == .nothingUsable, question != nil {
            return .paused(Phrase("Seçtiğin cihaz yeni bir kimlikle dönmüş olabilir. Radyo ekranında onayla.",
                                  "Your device may be back under a new identifier. Confirm it on the Radio screen."))
        }
        return .paused(Phrase { RadioWording.pause(r.phase) ?? "" })
    }

    private func face(_ r: RadioReading, _ now: TimeInterval) -> RadioFace {
        // Once a second, or the numbers cannot be read.
        if turn % 6 == 0 || levels.isEmpty {
            levels = Dictionary(uniqueKeysWithValues: r.links.compactMap { l in l.lastHeard.map { now - $0 < 5 } == true ? l.lastRSSI.map { (l.id, $0) } : nil })
        }
        var f = RadioFace(phase: r.phase)
        if case .calibrating(let p, let disturbed) = r.phase { f.phase = .calibrating(progress: (p * 100).rounded() / 100, disturbed: disturbed) }
        f.detected = r.detected; f.linksUsed = r.linksUsed; f.strongest = r.strongest; f.changed = r.changed
        f.minutes = Int(r.detectedFor / 60)
        f.rows = r.links.map { RadioRow($0, now: now, level: levels[$0.id]) }
        f.question = question
        return f
    }
}
