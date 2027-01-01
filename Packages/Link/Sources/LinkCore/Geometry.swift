import Foundation
import simd
import RadarKit

/// How the camera image must be turned so that "up in the room" is up in the picture. Same meaning as the
/// EXIF / CGImagePropertyOrientation cases of the same name.
public enum ImageTurn: Sendable, Equatable, CaseIterable {
    case up, down, left, right

    /// From gravity, not from the device orientation: the room phone may lean on a shelf in any way, with
    /// rotation lock on. ARKit's camera x runs along the long side of the sensor image, y up, z backwards.
    /// Keeps `previous` while the camera looks almost straight up or down, where "up" has no direction.
    public static func upright(cameraToWorld: simd_float4x4, previous: ImageTurn = .right) -> ImageTurn {
        let up = SIMD2(cameraToWorld.columns.0.y, cameraToWorld.columns.1.y)
        guard simd_length(up) > 0.25 else { return previous }
        if abs(up.y) >= abs(up.x) { return up.y > 0 ? .up : .down }
        return up.x > 0 ? .left : .right
    }

    /// Upright normalised point (origin top left) to sensor normalised point (origin top left).
    public func toSensor(_ p: SIMD2<Float>) -> SIMD2<Float> {
        switch self {
        case .up: p
        case .down: SIMD2(1 - p.x, 1 - p.y)
        case .right: SIMD2(p.y, 1 - p.x)
        case .left: SIMD2(1 - p.y, p.x)
        }
    }
}

/// Upright normalised image rectangle, origin top left, y down.
public struct ImageBox: Equatable, Sendable {
    public var minX, minY, maxX, maxY: Float
    public init(minX: Float, minY: Float, maxX: Float, maxY: Float) { self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY }
    public var width: Float { max(maxX - minX, 0) }
    public var height: Float { max(maxY - minY, 0) }
    public var area: Float { width * height }
    public func intersection(_ other: ImageBox) -> ImageBox {
        ImageBox(minX: max(minX, other.minX), minY: max(minY, other.minY), maxX: min(maxX, other.maxX), maxY: min(maxY, other.maxY))
    }
    public func overlap(_ other: ImageBox) -> Float {
        let shared = intersection(other).area
        let union = area + other.area - shared
        return union > 0 ? shared / union : 0
    }
    func grown(by share: Float) -> ImageBox {
        ImageBox(minX: max(minX - width * share, 0), minY: max(minY - height * share, 0), maxX: min(maxX + width * share, 1), maxY: min(maxY + height * share, 1))
    }
}

public struct CameraView: Sendable {
    public var cameraToWorld: simd_float4x4
    /// Pixels of the sensor image.
    public var focal: SIMD2<Float>
    public var centre: SIMD2<Float>
    public var imageSize: SIMD2<Float>
    public var turn: ImageTurn

    public init(cameraToWorld: simd_float4x4, focal: SIMD2<Float>, centre: SIMD2<Float>, imageSize: SIMD2<Float>, turn: ImageTurn) {
        self.cameraToWorld = cameraToWorld; self.focal = focal; self.centre = centre; self.imageSize = imageSize; self.turn = turn
    }

    public var position: SIMD3<Float> { SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z) }

    /// World direction through an upright image point, scaled so that camera depth 1 is length factor 1.
    public func ray(_ point: SIMD2<Float>) -> SIMD3<Float> {
        let pixel = turn.toSensor(point) * imageSize
        let camera = SIMD4<Float>((pixel.x - centre.x) / focal.x, -(pixel.y - centre.y) / focal.y, -1, 0)
        let world = cameraToWorld * camera
        return SIMD3(world.x, world.y, world.z)
    }

    /// Where the camera looks, on the floor plane. Falls back to image-up when it looks straight down.
    public var heading: SIMD2<Float> {
        let forward = -SIMD2(cameraToWorld.columns.2.x, cameraToWorld.columns.2.z)
        if simd_length(forward) > 0.05 { return simd_normalize(forward) }
        let up = ray(SIMD2(0.5, 0)) - ray(SIMD2(0.5, 1))
        let flat = SIMD2(up.x, up.z)
        return simd_length(flat) > 1e-4 ? simd_normalize(flat) : SIMD2(0, -1)
    }

    /// Point on the floor seen in the middle of the image; used to mark alignment points.
    public func floorPoint(at point: SIMD2<Float> = SIMD2(0.5, 0.5), floorY: Float, maxDistance: Float = 6) -> SIMD3<Float>? {
        let direction = ray(point), origin = position
        guard direction.y < -1e-4 else { return nil }
        let t = (floorY - origin.y) / direction.y
        guard t > 0 else { return nil }
        let hit = origin + direction * t
        return simd_distance(SIMD2(hit.x, hit.z), SIMD2(origin.x, origin.z)) <= maxDistance ? hit : nil
    }
}

public struct FloorCandidate: Sendable, Equatable {
    public var y: Float
    public var area: Float
    /// ARKit classified it as floor.
    public var isFloor: Bool
    public init(y: Float, area: Float, isFloor: Bool) { self.y = y; self.area = area; self.isFloor = isFloor }
}

public struct Floor: Sendable, Equatable {
    public var y: Float
    /// False: only the lowest large surface seen so far. It may be a table.
    public var isConfirmed: Bool
    public init(y: Float, isConfirmed: Bool) { self.y = y; self.isConfirmed = isConfirmed }

    public static func choose(from planes: [FloorCandidate], cameraY: Float) -> Floor? {
        let below = planes.filter { $0.y < cameraY - 0.15 && $0.area > 0.1 }
        if let best = below.filter(\.isFloor).max(by: { $0.area < $1.area }) { return Floor(y: best.y, isConfirmed: true) }
        return below.filter { $0.area > 0.3 }.min { $0.y < $1.y }.map { Floor(y: $0.y, isConfirmed: false) }
    }
}

/// What the image says about one subject.
public struct SubjectView: Sendable {
    public var subject: Subject
    public var box: ImageBox
    /// Lowest point (between the feet) and highest point of the outline, or of the box if there is no outline.
    public var foot: SIMD2<Float>
    public var top: SIMD2<Float>
    /// A point on the body and its LiDAR depth in metres along the camera axis.
    public var depth: (point: SIMD2<Float>, metres: Float)?
    public init(subject: Subject, box: ImageBox, foot: SIMD2<Float>? = nil, top: SIMD2<Float>? = nil, depth: (point: SIMD2<Float>, metres: Float)? = nil) {
        self.subject = subject; self.box = box; self.depth = depth
        self.foot = foot ?? SIMD2((box.minX + box.maxX) / 2, box.maxY)
        self.top = top ?? SIMD2((box.minX + box.maxX) / 2, box.minY)
    }
}

public struct Placement: Sendable, Equatable {
    public enum Method: Sendable, Equatable { case depth, foot, head }
    public var position: SIMD3<Float>
    /// nil when this image did not show it.
    public var height: Float?
    public var width: Float?
    /// Heights above the floor between which this image shows the subject. Hidden or cut off feet are not in it.
    public var span: ClosedRange<Float>?
    /// Expected position error in metres, used to weigh the measurement against others.
    public var sigma: Float
    public var method: Method
}

/// What was measured earlier about the subject now standing at this place in the image.
public struct KnownSubject: Sendable, Equatable {
    public var height: Float
    public var position: SIMD3<Float>
    public init(height: Float, position: SIMD3<Float>) { self.height = height; self.position = position }
}

public enum SubjectPlacer {
    /// Assumed error of a detected image edge, radians. A working value for weighing, never shown to the user.
    static let edgeError: Float = 0.012
    /// Beyond this expected error a position is not worth showing.
    static let maxSigma: Float = 1.2
    static let imageMargin: Float = 0.012

    /// Wider than this can only mean that the assumed distance is too large.
    static func widest(_ subject: Subject) -> Float { switch subject { case .person: 1.3; case .cat: 0.9; case .dog: 1.5 } }
    /// Taller than this can only mean that the lowest visible point is not on the floor.
    static func tallest(_ subject: Subject) -> Float { switch subject { case .person: 2.15; case .cat: 0.6; case .dog: 1.2 } }

    public static func place(_ view: SubjectView, camera: CameraView, floor: Floor?, known: KnownSubject? = nil) -> Result<Placement, PlacementError> {
        guard let floor else { return .failure(PlacementError(.noFloor)) }
        let origin = camera.position
        let feetCut = view.box.maxY > 1 - imageMargin, topCut = view.box.minY < imageMargin
        let sidesCut = view.box.minX < imageMargin || view.box.maxX > 1 - imageMargin

        func measuredWidth(depth: Float) -> Float? {
            guard !sidesCut else { return nil }
            let middle = (view.box.minY + view.box.maxY) / 2
            let width = simd_distance(camera.ray(SIMD2(view.box.minX, middle)), camera.ray(SIMD2(view.box.maxX, middle))) * depth
            return width > 0.02 && width < 4 ? width : nil
        }
        /// Height of the point on `ray` above the floor, at a given horizontal distance.
        func rise(_ ray: SIMD3<Float>, distance: Float) -> Float? {
            let flat = simd_length(SIMD2(ray.x, ray.z))
            guard flat > 0.05 else { return nil }
            return origin.y + ray.y * distance / flat - floor.y
        }
        func flatDistance(_ p: SIMD3<Float>, _ q: SIMD3<Float>) -> Float { simd_distance(SIMD2(p.x, p.z), SIMD2(q.x, q.z)) }
        func cameraDepth(_ p: SIMD3<Float>) -> Float {
            let back = SIMD3(camera.cameraToWorld.columns.2.x, camera.cameraToWorld.columns.2.y, camera.cameraToWorld.columns.2.z)
            return -simd_dot(p - origin, back)
        }

        /// Where the visible piece begins and ends when the subject stands at this distance.
        func visible(distance: Float) -> ClosedRange<Float>? {
            guard let low = rise(camera.ray(view.foot), distance: distance), let high = rise(camera.ray(view.top), distance: distance) else { return nil }
            // A foot measured a little below the floor stands on it.
            let bottom = max(low, 0)
            guard high <= 3, high - bottom > 0.03, high - bottom <= Self.tallest(view.subject) + 0.25 else { return nil }
            return bottom...high
        }

        // 1. LiDAR sees the body itself, so hidden feet do not matter.
        if let depth = view.depth, (0.3...6).contains(depth.metres) {
            let body = origin + camera.ray(depth.point) * depth.metres
            let distance = flatDistance(body, origin)
            var height: Float?
            if !topCut, let top = rise(camera.ray(view.top), distance: distance) {
                let bottom = feetCut ? 0 : rise(camera.ray(view.foot), distance: distance) ?? 0
                // An animal on a sofa is as tall as itself, not as tall as itself plus the sofa.
                let value = view.subject != .person && bottom > 0.2 ? top - bottom : top
                height = (0.05...tallest(view.subject)).contains(value) ? value : nil
            }
            return .success(Placement(position: SIMD3(body.x, floor.y, body.z), height: height, width: measuredWidth(depth: depth.metres),
                                      span: visible(distance: distance), sigma: 0.08 + 0.02 * depth.metres, method: .depth))
        }

        // 2. The lowest visible point stands on the floor.
        if !feetCut {
            guard let hit = camera.floorPoint(at: view.foot, floorY: floor.y, maxDistance: 15) else {
                return placeByHead()
            }
            let distance = flatDistance(hit, origin), cameraHeight = origin.y - floor.y
            let height = topCut ? nil : rise(camera.ray(view.top), distance: distance)
            // Too tall for its kind: something hides the feet, and the ray passes over it to a floor point too far away.
            // With the camera near head height the height says little, but the width still gives it away.
            if let height, height > tallest(view.subject) { return placeByHead() }
            let width = measuredWidth(depth: cameraDepth(hit))
            if let width, width > widest(view.subject) { return placeByHead() }
            // Suddenly much taller than before: hidden feet, or somebody stood up. Whoever stood up is still in the same place.
            if let height, let known, height > known.height * 1.2 + 0.05, case .success(let byHead) = placeByHead(),
               flatDistance(byHead.position, known.position) < flatDistance(hit, known.position) { return .success(byHead) }
            let sigma = 0.05 + edgeError * (cameraHeight * cameraHeight + distance * distance) / max(cameraHeight, 0.05)
            // Nobody moves this far between two images while staying at the same place in the picture.
            if let known, flatDistance(hit, known.position) > max(0.8, 2 * sigma) { return placeByHead() }
            guard sigma <= maxSigma else { return .failure(PlacementError(.tooFar)) }
            return .success(Placement(position: hit, height: height.flatMap { $0 > 0.05 ? $0 : nil }, width: width,
                                      span: visible(distance: distance), sigma: sigma, method: .foot))
        }
        return placeByHead()

        // 3. Feet not visible, but this same subject's height was measured earlier: put the head at that height.
        func placeByHead() -> Result<Placement, PlacementError> {
            guard let knownHeight = known?.height, !topCut else { return .failure(PlacementError(.feetHidden)) }
            let ray = camera.ray(view.top), drop = floor.y + knownHeight - origin.y
            let slope = ray.y / max(simd_length(SIMD2(ray.x, ray.z)), 1e-4)
            // With the camera near head height the ray runs along the plane and the answer means nothing.
            guard abs(slope) > 0.08, drop / slope > 0 else { return .failure(PlacementError(.feetHidden)) }
            let distance = drop / slope
            let sigma = 0.25 + (edgeError * distance + 0.05) / abs(slope)
            guard sigma <= maxSigma, distance < 10 else { return .failure(PlacementError(.feetHidden)) }
            let flat = simd_normalize(SIMD2(ray.x, ray.z)) * distance
            let position = SIMD3(origin.x + flat.x, floor.y, origin.z + flat.y)
            return .success(Placement(position: position, height: nil, width: measuredWidth(depth: cameraDepth(position + SIMD3(0, knownHeight / 2, 0))),
                                      span: visible(distance: distance), sigma: sigma, method: .head))
        }
    }
}

public struct PlacementError: Error, Equatable, Sendable {
    public var reason: UnplacedSubject.Reason
    init(_ reason: UnplacedSubject.Reason) { self.reason = reason }
}

/// LiDAR depth of a body from depths sampled inside its outline. The outline's edge catches background, hence the median.
public enum BodyDepth {
    public static func estimate(_ samples: [(point: SIMD2<Float>, metres: Float)]) -> (point: SIMD2<Float>, metres: Float)? {
        let valid = samples.filter { $0.metres.isFinite && $0.metres > 0.2 && $0.metres < 6 }
        guard valid.count >= 8 else { return nil }
        let median = valid.map(\.metres).sorted()[valid.count / 2]
        let near = valid.filter { abs($0.metres - median) < 0.12 * median + 0.1 }
        // A mix of depths without a clear body is not a measurement.
        guard near.count * 2 >= valid.count else { return nil }
        return (near.map(\.point).reduce(SIMD2<Float>.zero, +) / Float(near.count), near.map(\.metres).reduce(0, +) / Float(near.count))
    }
}
