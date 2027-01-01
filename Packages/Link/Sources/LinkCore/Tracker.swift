import Foundation
import simd
import RadarKit

/// One placed detection from one image.
public struct Detection: Sendable {
    public var subject: Subject
    public var confidence: Float
    public var position: SIMD3<Float>
    public var sigma: Float
    public var height: Float?
    public var width: Float?
    public var outline: [SIMD2<Float>]
    /// Heights above the floor of the outline's lowest and highest point. Without them the outline cannot be drawn.
    public var span: ClosedRange<Float>?
    public var box: ImageBox
    /// How the position was measured.
    public var method: Placement.Method?
    public init(subject: Subject, confidence: Float, position: SIMD3<Float>, sigma: Float, height: Float?, width: Float? = nil,
                outline: [SIMD2<Float>] = [], span: ClosedRange<Float>? = nil, box: ImageBox, method: Placement.Method? = nil) {
        self.subject = subject; self.confidence = confidence; self.position = position; self.sigma = sigma
        self.height = height; self.width = width; self.outline = span == nil ? [] : outline; self.span = span; self.box = box; self.method = method
    }
    public init(subject: Subject, confidence: Float, placement: Placement, outline: [SIMD2<Float>], box: ImageBox) {
        self.init(subject: subject, confidence: confidence, position: placement.position, sigma: placement.sigma, height: placement.height,
                  width: placement.width, outline: outline, span: placement.span, box: box, method: placement.method)
    }
}

/// Keeps identities over time. Reports only measured subjects: a position is never extrapolated, and a subject
/// that is no longer seen disappears within `forgetAfter`.
public struct SubjectTracker: Sendable {
    public struct Settings: Sendable {
        /// Images in which a subject must be found before it is reported. One false detection shows nothing.
        public var confirmations = 3
        public var forgetAfter: TimeInterval = 0.7
        /// Reported without a fresh measurement for at most this long, carrying its old time.
        public var reportFor: TimeInterval = 0.35
        /// Typical change of walking speed, m/s².
        public var acceleration: Float = 2.5
        /// 99 % point of chi-square with two degrees of freedom.
        public var gate: Float = 9.21
        /// Faster than this is another subject.
        public var maxSpeed: Float = 6
        public init() {}
    }

    /// Constant-velocity Kalman filter for one axis.
    private struct Axis: Sendable {
        var x: Float, v: Float = 0
        var pxx: Float, pxv: Float = 0, pvv: Float = 1
        mutating func predict(_ dt: Float, _ acceleration: Float) {
            let q = acceleration * acceleration
            x += v * dt
            pxx += 2 * dt * pxv + dt * dt * pvv + q * dt * dt * dt * dt / 4
            pxv += dt * pvv + q * dt * dt * dt / 2
            pvv += q * dt * dt
        }
        mutating func update(_ z: Float, _ r: Float) {
            let s = pxx + r, kx = pxx / s, kv = pxv / s, innovation = z - x
            x += kx * innovation; v += kv * innovation
            pvv -= kv * pxv; pxv *= 1 - kx; pxx *= 1 - kx
        }
    }

    private struct Track: Sendable {
        var id = UUID()
        var x: Axis, z: Axis
        var y: Float
        var votes: [Subject: Float]
        var heights: [Float]
        var width: Float?
        /// From one and the same image.
        var outline: (points: [SIMD2<Float>], span: ClosedRange<Float>, time: TimeInterval)?
        var box: ImageBox
        var hits = 1
        var predictedAt: TimeInterval
        var seenAt: TimeInterval
        var seenPosition: SIMD2<Float>
        /// Measured positions of the last seconds, for telling movement from jitter.
        var path: [MovementTest.Sample]
        var confidence: Float
        var isConfirmed = false
        var subject: Subject { votes.max { ($0.value, $0.key.rawValue) < ($1.value, $1.key.rawValue) }!.key }
        var height: Float? { heights.isEmpty ? nil : heights.sorted()[heights.count / 2] }
    }

    public var settings: Settings
    private var tracks: [Track] = []
    private var lastTime: TimeInterval?
    public init(settings: Settings = Settings()) { self.settings = settings }

    public mutating func reset() { tracks.removeAll(); lastTime = nil }

    /// What was measured earlier about whatever stands at this place in the image. Used when the feet disappear.
    public func known(for subject: Subject, box: ImageBox) -> KnownSubject? {
        tracks.filter { $0.isConfirmed && $0.heights.count >= 3 && Self.sameKind($0.subject, subject) && $0.box.overlap(box) > 0.3 }
            .max { $0.box.overlap(box) < $1.box.overlap(box) }
            .flatMap { track in track.height.map { KnownSubject(height: $0, position: SIMD3(track.seenPosition.x, track.y, track.seenPosition.y)) } }
    }

    public mutating func update(_ detections: [Detection], at time: TimeInterval) -> [PlacedSubject] {
        // Time running backwards or a long gap: nothing known about who is who.
        if let lastTime, time <= lastTime || time - lastTime > 1.5 { tracks.removeAll() }
        lastTime = time
        for i in tracks.indices {
            let dt = Float(time - tracks[i].predictedAt)
            tracks[i].x.predict(dt, settings.acceleration); tracks[i].z.predict(dt, settings.acceleration)
            tracks[i].predictedAt = time
        }

        var pairs: [(cost: Float, track: Int, detection: Int)] = []
        for (t, track) in tracks.enumerated() {
            for (d, detection) in detections.enumerated() where Self.sameKind(track.subject, detection.subject) {
                let r = detection.sigma * detection.sigma
                let dx = detection.position.x - track.x.x, dz = detection.position.z - track.z.x
                let distance = dx * dx / (track.x.pxx + r) + dz * dz / (track.z.pxx + r)
                let jump = simd_distance(SIMD2(detection.position.x, detection.position.z), track.seenPosition)
                guard distance <= settings.gate,
                      jump <= settings.maxSpeed * Float(time - track.seenAt) + 2 * detection.sigma + 0.2 else { continue }
                // The picture breaks ties when two subjects cross.
                // Whoever is known already has the first claim: one stray position must not start a second, newer self
                // that takes over and has to be watched from the beginning.
                pairs.append((distance + 2 * (1 - track.box.overlap(detection.box)) + (track.isConfirmed ? 0 : 2 * settings.gate), t, d))
            }
        }
        var usedTracks = Set<Int>(), usedDetections = Set<Int>()
        for pair in pairs.sorted(by: { $0.cost < $1.cost }) where !usedTracks.contains(pair.track) && !usedDetections.contains(pair.detection) {
            usedTracks.insert(pair.track); usedDetections.insert(pair.detection)
            absorb(detections[pair.detection], into: pair.track, at: time)
        }

        tracks.removeAll { track in
            let missing = time - track.seenAt
            // An unconfirmed subject may miss one image, no more.
            return missing > (track.isConfirmed ? settings.forgetAfter : 0.25)
        }

        for (d, detection) in detections.enumerated() where !usedDetections.contains(d) {
            // The same body found twice in one image must not become two subjects.
            let isDouble = tracks.contains { Self.sameKind($0.subject, detection.subject) && $0.seenAt == time && $0.box.overlap(detection.box) > 0.7 }
            if !isDouble { tracks.append(newTrack(detection, at: time)) }
        }
        return tracks.compactMap { report($0, at: time) }
    }

    private static func sameKind(_ a: Subject, _ b: Subject) -> Bool { (a == .person) == (b == .person) }

    private func newTrack(_ d: Detection, at time: TimeInterval) -> Track {
        let p = d.sigma * d.sigma
        return Track(x: Axis(x: d.position.x, pxx: p), z: Axis(x: d.position.z, pxx: p), y: d.position.y, votes: [d.subject: d.confidence],
                     heights: d.height.map { [$0] } ?? [], width: d.width, outline: Self.outline(of: d, at: time), box: d.box,
                     predictedAt: time, seenAt: time, seenPosition: SIMD2(d.position.x, d.position.z), path: [Self.sample(d, at: time)], confidence: d.confidence)
    }

    private static func sample(_ d: Detection, at time: TimeInterval) -> MovementTest.Sample {
        MovementTest.Sample(time: time, place: SIMD2(d.position.x, d.position.z), sigma: d.sigma, method: d.method)
    }
    private static func outline(of d: Detection, at time: TimeInterval) -> (points: [SIMD2<Float>], span: ClosedRange<Float>, time: TimeInterval)? {
        guard let span = d.span, d.outline.count >= 3 else { return nil }
        return (d.outline, span, time)
    }

    private mutating func absorb(_ d: Detection, into index: Int, at time: TimeInterval) {
        let r = d.sigma * d.sigma
        tracks[index].x.update(d.position.x, r); tracks[index].z.update(d.position.z, r)
        tracks[index].y = d.position.y
        for key in tracks[index].votes.keys { tracks[index].votes[key]! *= 0.95 }
        tracks[index].votes[d.subject, default: 0] += d.confidence
        if let height = d.height {
            tracks[index].heights.append(height)
            if tracks[index].heights.count > 15 { tracks[index].heights.removeFirst() }
        }
        if let width = d.width { tracks[index].width = width }
        if let outline = Self.outline(of: d, at: time) { tracks[index].outline = outline }
        tracks[index].path.removeAll { time - $0.time > MovementTest.memory }
        tracks[index].path.append(Self.sample(d, at: time))
        tracks[index].box = d.box
        tracks[index].seenAt = time
        tracks[index].seenPosition = SIMD2(d.position.x, d.position.z)
        tracks[index].confidence += 0.3 * (d.confidence - tracks[index].confidence)
        tracks[index].hits += 1
        if tracks[index].hits >= settings.confirmations { tracks[index].isConfirmed = true }
    }

    private func report(_ track: Track, at time: TimeInterval) -> PlacedSubject? {
        let age = time - track.seenAt
        guard track.isConfirmed, age <= settings.reportFor else { return nil }
        // Between measurements, show where it was seen, not where it might be by now.
        let position = age == 0 ? SIMD2(track.x.x, track.z.x) : track.seenPosition
        let outline = track.outline.flatMap { time - $0.time <= settings.reportFor ? $0 : nil }
        return PlacedSubject(tracked: TrackedSubject(id: track.id, subject: track.subject, position: SIMD3(position.x, track.y, position.y),
                                                     height: track.height ?? 0, outline: outline?.points ?? [], time: track.seenAt,
                                                     confidence: min(max(track.confidence, 0), 1),
                                                     outlineBottom: outline?.span.lowerBound ?? 0, outlineTop: outline?.span.upperBound),
                             width: track.width, speed: MovementTest.speed(track.path).map { min($0, settings.maxSpeed) })
    }
}
