#if os(iOS)
import ARKit
import CoreImage
import RadarKit
import LinkCore

/// The room phone's eye. Owns the AR session, analyses about ten images a second and hands out measurements only.
/// Camera images live in memory for the duration of one analysis (and, during setup, one preview); they are never
/// written or sent.
/// Not an actor because ARKit calls its delegate on a dispatch queue; all mutable state is confined to that queue.
final class NodeCamera: NSObject, ARSessionDelegate, @unchecked Sendable {
    private let session = ARSession()
    private let queue = DispatchQueue(label: "wallradar.node.camera", qos: .userInitiated)
    private let detector = SubjectDetector()

    // Everything below is touched on `queue` only.
    private var isRunning = false
    private var isPausedForHeat = false
    private var status = NodeStatus()
    private var epoch = UUID()
    private var map: (id: UUID, isRecognised: Bool)?
    private var trackingNormalSince: TimeInterval?
    private var turn = ImageTurn.right
    private var floor: Floor?
    private var floorCheckedAt: TimeInterval = 0
    private var latest: (camera: CameraView, time: TimeInterval)?
    private var tracker = SubjectTracker()
    private var isAnalysing = false
    private var analysedAt: TimeInterval = 0
    private var rate = RateMeter()
    private var sequence: UInt32 = 0
    private var timer: DispatchSourceTimer?
    private var previewAt: TimeInterval = 0
    private var wantsPreview = false
    private let previewer = PreviewRenderer()

    /// All called on a private queue.
    struct Handlers {
        var onFrame: (SubjectFrame) -> Void = { _ in }
        var onStatus: (NodeStatus) -> Void = { _ in }
        var onPreview: (CGImage) -> Void = { _ in }
        /// The origin moved: points marked earlier are void.
        var onNewEpoch: (UUID) -> Void = { _ in }
    }
    private var handlers = Handlers()

    static var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }

    override init() {
        super.init()
        session.delegate = self
        session.delegateQueue = queue
    }

    /// - Parameter map: a scan kept from last time; the camera then looks for its place in it.
    func start(_ handlers: Handlers, map: (id: UUID, value: ARWorldMap)?) {
        queue.async { [self] in
            guard !isRunning else { return }
            self.handlers = handlers
            isRunning = true; isPausedForHeat = false
            sequence = 0
            status = NodeStatus(camera: .starting, hasLiDAR: Self.hasLiDAR)
            restartWorld(with: map?.value, id: map?.id)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: 1)
            timer.setEventHandler { [weak self] in self?.everySecond() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            isRunning = false
            handlers = Handlers()
            timer?.cancel(); timer = nil
            session.pause()
            latest = nil; floor = nil; map = nil
            tracker.reset()
        }
    }

    /// nil: forget the map and use this phone's own origin.
    func use(map: ARWorldMap?, id: UUID?) { queue.async { [self] in if isRunning { restartWorld(with: map, id: id) } } }

    func setPreview(_ on: Bool) { queue.async { [self] in wantsPreview = on } }

    /// Floor point under the middle of the preview, in this phone's own coordinates.
    func markFloorPoint() async -> Result<(point: SIMD3<Float>, epoch: UUID), FloorMark.Problem> {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let latest, status.position == .local, uptime - latest.time < 0.5 else { continuation.resume(returning: .failure(.notReady)); return }
                continuation.resume(returning: FloorMark.point(camera: latest.camera, floor: floor).map { ($0, epoch) })
            }
        }
    }

    private static var hasLiDAR: Bool { ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) }
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func configuration() -> ARWorldTrackingConfiguration {
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = .horizontal
        if Self.hasLiDAR { configuration.frameSemantics.insert(.sceneDepth) }
        // Full 4:3 field of view sees more of the room; the lowest frame rate keeps the phone cool.
        let wide = ARWorldTrackingConfiguration.supportedVideoFormats.filter {
            $0.captureDeviceType == .builtInWideAngleCamera && $0.imageResolution.width / $0.imageResolution.height < 1.4 && $0.imageResolution.width <= 1920
        }
        if let format = wide.min(by: { $0.framesPerSecond < $1.framesPerSecond }) { configuration.videoFormat = format }
        return configuration
    }

    private func restartWorld(with worldMap: ARWorldMap?, id: UUID?) {
        let configuration = configuration()
        configuration.initialWorldMap = worldMap
        map = worldMap == nil ? nil : id.map { ($0, false) }
        epoch = UUID()
        trackingNormalSince = nil; floor = nil; latest = nil
        tracker.reset()
        status.position = map == nil ? .searching : .relocalising
        status.floor = .missing
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        handlers.onNewEpoch(epoch)
        handlers.onStatus(status)
    }

    private func everySecond() {
        guard isRunning else { return }
        status.heat = Self.heat
        if status.heat == .critical, !isPausedForHeat {
            isPausedForHeat = true
            status.camera = .tooHot
            session.pause()
            tracker.reset()
        } else if isPausedForHeat, status.heat != .critical, status.heat != .hot {
            isPausedForHeat = false
            status.camera = .starting
            // No reset: ARKit finds its old origin again, and until then no position is reported.
            session.run(configuration())
        }
        status.analysisRate = min(Float(rate.rate(at: uptime)), 120)
        handlers.onStatus(status)
    }

    private static var heat: NodeStatus.Heat {
        switch ProcessInfo.processInfo.thermalState { case .nominal: .normal; case .fair: .warm; case .serious: .hot; case .critical: .critical; @unknown default: .hot }
    }

    // MARK: ARSessionDelegate, on `queue`

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard isRunning, !isPausedForHeat else { return }
        let now = uptime
        if status.camera != .running { status.camera = .running; handlers.onStatus(status) }
        turn = ImageTurn.upright(cameraToWorld: frame.camera.transform, previous: turn)
        let k = frame.camera.intrinsics, size = frame.camera.imageResolution
        let camera = CameraView(cameraToWorld: frame.camera.transform, focal: SIMD2(k.columns.0.x, k.columns.1.y),
                                centre: SIMD2(k.columns.2.x, k.columns.2.y), imageSize: SIMD2(Float(size.width), Float(size.height)), turn: turn)
        latest = (camera, now)
        updateTracking(frame, now: now)
        if let light = frame.lightEstimate { status.light = NodePolicy.light(ambientIntensity: light.ambientIntensity, previous: status.light) }
        if now - floorCheckedAt > 0.5 {
            floorCheckedAt = now
            floor = Floor.choose(from: frame.anchors.compactMap(FloorCandidate.init), cameraY: camera.position.y)
            status.floor = floor.map { $0.isConfirmed ? .found : .guessed } ?? .missing
        }
        if wantsPreview, now - previewAt > 0.08 {
            previewAt = now
            if let image = previewer.render(frame.capturedImage) { handlers.onPreview(image) }
        }
        // One image at a time; ARKit stops delivering when several frames are held.
        guard !isAnalysing, let interval = NodePolicy.interval(status.heat), now - analysedAt >= interval - 0.01 else { return }
        analysedAt = now
        isAnalysing = true
        let capture = Capture(image: frame.capturedImage, depth: frame.sceneDepth?.depthMap, depthConfidence: frame.sceneDepth?.confidenceMap,
                              camera: camera, time: Date().timeIntervalSinceReferenceDate - (now - frame.timestamp), epoch: epoch)
        let outline = NodePolicy.wantsAnimalOutline(status.heat)
        Task.detached(priority: .userInitiated) { [detector] in
            let seen = try? await detector.detect(in: capture.image, turn: capture.camera.turn, animalOutline: outline)
            self.queue.async { self.finish(capture, seen: seen) }
        }
    }

    private struct Capture: @unchecked Sendable {
        var image: CVPixelBuffer, depth: CVPixelBuffer?, depthConfidence: CVPixelBuffer?
        var camera: CameraView, time: TimeInterval, epoch: UUID
    }

    private func updateTracking(_ frame: ARFrame, now: TimeInterval) {
        guard case .normal = frame.camera.trackingState else {
            trackingNormalSince = nil
            status.position = map.map { $0.isRecognised ? .searching : .relocalising } ?? .searching
            return
        }
        let since = trackingNormalSince ?? now
        trackingNormalSince = since
        // Right after a start the state can flicker; a second of steady tracking is asked for before trusting a map.
        if map?.isRecognised == false, now - since > 1 { map?.isRecognised = true }
        status.position = map.map { $0.isRecognised ? .shared : .relocalising } ?? .local
    }

    private func finish(_ capture: Capture, seen: [SeenSubject]?) {
        isAnalysing = false
        // The world may have been restarted or stopped while Vision was working.
        guard isRunning, !isPausedForHeat, capture.epoch == epoch, let seen else { return }
        rate.tick(uptime)
        let isPlaced = status.position == .local || status.position == .shared
        var detections: [Detection] = [], unplaced: [UnplacedSubject] = []
        for subject in seen.prefix(LinkProtocol.maxTracked) {
            guard isPlaced else { unplaced.append(UnplacedSubject(subject: subject.subject, reason: .notTracking)); continue }
            let depth = capture.depth.flatMap { map in
                BodyDepth.estimate(DepthReader.samples(at: subject.shape?.interior ?? [], turn: capture.camera.turn, depth: map, confidence: capture.depthConfidence))
            }
            let view = SubjectView(subject: subject.subject, box: subject.box, foot: subject.shape?.foot, top: subject.shape?.top, depth: depth)
            switch SubjectPlacer.place(view, camera: capture.camera, floor: floor, known: tracker.known(for: subject.subject, box: subject.box)) {
            case .success(let place):
                detections.append(Detection(subject: subject.subject, confidence: subject.confidence * (floor?.isConfirmed == true ? 1 : NodePolicy.guessedFloorWeight), placement: place,
                                            outline: subject.shape?.outline ?? [], box: subject.box))
            case .failure(let error): unplaced.append(UnplacedSubject(subject: subject.subject, reason: error.reason))
            }
        }
        let subjects = tracker.update(detections, at: capture.time)
        sequence &+= 1
        let space: SpatialFrame = map.flatMap { $0.isRecognised ? .shared(mapID: $0.id) : nil } ?? .local(epoch: epoch)
        handlers.onFrame(SubjectFrame(sequence: sequence, time: capture.time, space: space, cameraPosition: capture.camera.position,
                             cameraHeading: capture.camera.heading, subjects: Array(subjects.prefix(LinkProtocol.maxTracked)), unplaced: unplaced))
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard isRunning else { return }
        status.camera = (error as? ARError)?.code == .cameraUnauthorized ? .denied : .failed
        tracker.reset()
        handlers.onStatus(status)
    }

    func sessionWasInterrupted(_ session: ARSession) {
        guard isRunning, !isPausedForHeat else { return }
        status.camera = .interrupted; trackingNormalSince = nil
        tracker.reset()
        handlers.onStatus(status)
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        guard isRunning, !isPausedForHeat else { return }
        status.camera = .starting
        handlers.onStatus(status)
    }

    /// Keep the origin: positions are withheld until ARKit has found it again.
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }
}

extension FloorCandidate {
    init?(_ anchor: ARAnchor) {
        guard let plane = anchor as? ARPlaneAnchor, plane.alignment == .horizontal else { return nil }
        let centre = plane.transform * SIMD4(plane.center, 1)
        self.init(y: centre.y, area: plane.planeExtent.width * plane.planeExtent.height, isFloor: plane.classification == .floor)
    }
}

/// Marking a floor point with the middle of the picture; the same rule on both phones.
enum FloorMark {
    enum Problem: Error { case notReady, noFloor, notOnFloor }

    static func point(camera: CameraView, floor: Floor?) -> Result<SIMD3<Float>, Problem> {
        // An unconfirmed floor may be a table; then the two phones would disagree about height.
        guard let floor, floor.isConfirmed || !ARPlaneAnchor.isClassificationSupported else { return .failure(.noFloor) }
        guard let point = camera.floorPoint(floorY: floor.y) else { return .failure(.notOnFloor) }
        return .success(point)
    }
}

/// Reads LiDAR depth (metres, Float32, sensor orientation) at upright image points. Low-confidence pixels are skipped.
enum DepthReader {
    static func samples(at points: [SIMD2<Float>], turn: ImageTurn, depth: CVPixelBuffer, confidence: CVPixelBuffer?) -> [(point: SIMD2<Float>, metres: Float)] {
        guard !points.isEmpty, CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferLockBaseAddress(depth, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        let width = CVPixelBufferGetWidth(depth), height = CVPixelBufferGetHeight(depth), stride = CVPixelBufferGetBytesPerRow(depth)
        guard let base = CVPixelBufferGetBaseAddress(depth) else { return [] }
        var confidenceBase: UnsafeMutableRawPointer?, confidenceStride = 0
        if let confidence, CVPixelBufferGetWidth(confidence) == width, CVPixelBufferGetHeight(confidence) == height,
           CVPixelBufferLockBaseAddress(confidence, .readOnly) == kCVReturnSuccess {
            confidenceBase = CVPixelBufferGetBaseAddress(confidence); confidenceStride = CVPixelBufferGetBytesPerRow(confidence)
        }
        defer { if let confidence, confidenceBase != nil { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) } }
        return points.compactMap { point in
            let p = turn.toSensor(point)
            let x = min(max(Int(p.x * Float(width)), 0), width - 1), y = min(max(Int(p.y * Float(height)), 0), height - 1)
            if let confidenceBase, confidenceBase.load(fromByteOffset: y * confidenceStride + x, as: UInt8.self) < UInt8(ARConfidenceLevel.medium.rawValue) { return nil }
            return (point, base.load(fromByteOffset: y * stride + x * 4, as: Float.self))
        }
    }
}

/// Small upright picture for aiming, for this phone's own screen only. The interface is portrait, so it is always
/// turned the same way.
final class PreviewRenderer {
    private let context = CIContext(options: [.cacheIntermediates: false])

    func render(_ buffer: CVPixelBuffer) -> CGImage? {
        let image = CIImage(cvPixelBuffer: buffer).oriented(.right)
        let scale = 540 / image.extent.width
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(small, from: small.extent)
    }
}
#endif
