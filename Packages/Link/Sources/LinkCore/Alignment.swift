import Foundation
import simd

/// Rotation about the vertical plus a shift: all that can differ between two ARKit worlds, since both know gravity.
public struct WorldAlignment: Codable, Equatable, Sendable {
    public var yaw: Float
    public var translation: SIMD3<Float>
    /// Root mean square distance left between the marked points after aligning, metres.
    public var residual: Float

    public enum Failure: Error, Equatable, Sendable {
        case needsTwoPoints
        /// Points too close together: a small marking error would turn the whole room.
        case tooClose
        /// The two phones measured different distances between "the same" points.
        case mismatch(Float)
    }

    static let minSpread: Float = 0.8

    public func apply(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let c = cos(yaw), s = sin(yaw)
        return SIMD3(c * p.x + s * p.z, p.y, -s * p.x + c * p.z) + translation
    }
    /// Same rotation for a direction on the floor (x, z).
    public func rotate(_ d: SIMD2<Float>) -> SIMD2<Float> { SIMD2(cos(yaw) * d.x + sin(yaw) * d.y, -sin(yaw) * d.x + cos(yaw) * d.y) }

    /// Least-squares fit for the same floor points marked on both phones in the same order.
    /// Two points cannot reveal a swapped order; the screen has to number them.
    public static func solve(from source: [SIMD3<Float>], to target: [SIMD3<Float>]) -> Result<WorldAlignment, Failure> {
        guard source.count == target.count, source.count >= 2 else { return .failure(.needsTwoPoints) }
        let n = Float(source.count)
        let a = source.reduce(.zero, +) / n, b = target.reduce(.zero, +) / n
        func spread(_ points: [SIMD3<Float>]) -> Float {
            var widest: Float = 0
            for p in points { for q in points { widest = max(widest, simd_distance(SIMD2(p.x, p.z), SIMD2(q.x, q.z))) } }
            return widest
        }
        let sourceSpread = spread(source), targetSpread = spread(target)
        guard min(sourceSpread, targetSpread) >= minSpread else { return .failure(.tooClose) }

        var along: Float = 0, across: Float = 0
        for (p, q) in zip(source, target) {
            let u = p - a, v = q - b
            along += u.x * v.x + u.z * v.z
            across += u.z * v.x - u.x * v.z
        }
        let yaw = atan2(across, along)
        var result = WorldAlignment(yaw: yaw, translation: .zero, residual: 0)
        result.translation = b - result.apply(a)
        let squares = zip(source, target).reduce(Float.zero) { $0 + simd_distance_squared(result.apply($1.0), $1.1) }
        result.residual = (squares / n).squareRoot()
        // A tenth of a metre is a careless tap; more means different points or a bad floor on one phone.
        let allowed = max(0.10, 0.04 * sourceSpread)
        return result.residual <= allowed ? .success(result) : .failure(.mismatch(result.residual))
    }

    public func apply(to frame: SubjectFrame) -> SubjectFrame {
        var frame = frame
        frame.cameraPosition = apply(frame.cameraPosition)
        frame.cameraHeading = rotate(frame.cameraHeading)
        for i in frame.subjects.indices { frame.subjects[i].tracked.position = apply(frame.subjects[i].tracked.position) }
        return frame
    }
}

/// Decides whether a frame's positions may be used in the viewer's world. The one place that answers it.
public struct SpatialGate: Sendable {
    /// Map this viewer sent and the room phone accepted.
    public private(set) var mapID: UUID?
    public private(set) var manual: (epoch: UUID, alignment: WorldAlignment)?
    public init() {}

    public mutating func acceptMap(_ id: UUID) { mapID = id }
    public mutating func setManual(_ alignment: WorldAlignment, epoch: UUID) { manual = (epoch, alignment) }
    /// The viewer's own AR world started over: nothing agreed before holds.
    public mutating func reset() { mapID = nil; manual = nil }
    public mutating func dropManual() { manual = nil }

    func accepts(_ space: SpatialFrame) -> Bool {
        switch space { case .shared(let id): id == mapID; case .local(let epoch): epoch == manual?.epoch }
    }

    /// The frame in the viewer's world, or nil if the two worlds are not aligned.
    public func shared(_ frame: SubjectFrame) -> SubjectFrame? {
        switch frame.space {
        case .shared(let id): id == mapID ? frame : nil
        case .local(let epoch): manual.flatMap { $0.epoch == epoch ? $0.alignment.apply(to: frame) : nil }
        }
    }
}

/// Two floor points marked on both phones, good for one origin of the room phone and one scan of the viewer.
public struct ManualAgreement: Codable, Equatable, Sendable {
    public var scan: UUID
    public var epoch: UUID
    public var alignment: WorldAlignment
    public init(scan: UUID, epoch: UUID, alignment: WorldAlignment) { self.scan = scan; self.epoch = epoch; self.alignment = alignment }
}

/// Finds an earlier agreement again after either phone was restarted, and notices when the room phone has lost the map.
public struct AlignmentWatch: Sendable {
    public enum Finding: Equatable, Sendable {
        case nothing
        /// The room phone stands in the scan this phone has now.
        case recognised(UUID)
        case agreed(ManualAgreement)
        /// It has the map and looks for its place in it.
        case searching
        /// It started over without the map; only sending it again helps.
        case lost
    }
    /// Right after a restart the messages may still change for a moment.
    public static let patience: TimeInterval = 2

    /// `MapOffer.id(for:)` of the scan this phone has now; nil while there is none or it is not known yet.
    public var scan: UUID?
    public var remembered: ManualAgreement?
    /// The user ended the agreement: it does not come back by itself.
    public var isDeclined = false
    private var strangeSince: TimeInterval?
    public init() {}

    /// - Parameter reliesOnMap: the screen says that the room phone knows the scan.
    public mutating func look(at space: SpatialFrame, position: NodeStatus.Position?, gate: SpatialGate, reliesOnMap: Bool,
                              now: TimeInterval) -> Finding {
        if gate.accepts(space) { strangeSince = nil; return .nothing }
        if !isDeclined, let scan {
            if space == .shared(mapID: scan) { strangeSince = nil; return .recognised(scan) }
            if let remembered, remembered.scan == scan, space == .local(epoch: remembered.epoch) { strangeSince = nil; return .agreed(remembered) }
        }
        guard reliesOnMap else { strangeSince = nil; return .nothing }
        let since = strangeSince ?? now
        strangeSince = since
        guard now - since > Self.patience else { return .nothing }
        return position == .relocalising ? .searching : .lost
    }

    /// Frames stopped; what comes next is judged anew.
    public mutating func interrupted() { strangeSince = nil }
}
