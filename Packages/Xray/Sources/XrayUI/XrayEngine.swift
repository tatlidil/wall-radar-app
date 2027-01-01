#if os(iOS)
import SwiftUI
import Combine
import ARKit
import AVFoundation
import RadarKit
import XrayCore

public enum XrayPhase: Equatable, Sendable {
    /// Reading the saved scan.
    case loading
    case noScan
    /// A scan exists, the camera is off.
    case map
    case scanning
    case scanPaused
    case saving
    /// Camera on, the phone does not know yet where it is.
    case locating
    /// Position known, the wall can be looked through.
    case looking
}

extension XrayPhase {
    /// A new scan is being made, waits unfinished or is being written.
    var isWalk: Bool { self == .scanning || self == .scanPaused || self == .saving }
}

/// Asks iOS to let the app work on for a moment after it has left the screen.
final class BackgroundTime: @unchecked Sendable {
    private let lock = NSLock()
    private var id = UIBackgroundTaskIdentifier.invalid
    @MainActor init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "scan") { [weak self] in self?.end() }
    }
    func end() {
        let task = lock.withLock { defer { id = .invalid }; return id }
        guard task != .invalid else { return }
        // iOS calls on the main thread when time is up, and expects the end before the call returns.
        if Thread.isMainThread { MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(task) } }
        else { DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(task) } }
    }
    deinit { end() }
}

/// Where the phone is in the scan's frame.
public struct XrayPose: Equatable, Sendable {
    public var position: SIMD3<Float>
    /// Unit viewing direction.
    public var forward: SIMD3<Float>
    public var time: TimeInterval
}

/// What stands in front of the phone, for the reading under the camera picture.
public struct XrayAim: Equatable, Sendable {
    /// Metres to the wall in the scan, along the view and on the floor plane.
    public var wallDistance: Float?
    public var roomBehind: UUID?
    public var scannedBehind: Bool
    static let none = XrayAim(wallDistance: nil, roomBehind: nil, scannedBehind: false)
}

/// Scans the home once with LiDAR, recognises it again later, and shows the saved geometry behind the wall.
///
/// The scan is never live, so this engine publishes no `Evidence`. Live information is only passed through:
/// `setRoomMotion` and `show(_:)`.
///
/// `start()` opens the camera and looks for the scanned home; without a scan it only says that one is needed.
/// `stop()` turns the camera off. An unfinished walk is kept until it is resumed or discarded, also when iOS closes the
/// app: a draft is written whenever a room is marked, the walk pauses or the app leaves the screen.
@MainActor public final class XrayEngine: NSObject, SensorEngine, FloorPlanSource, SubjectSink {
    public let kind: SensorKind = .xray
    @Published public private(set) var state: SensorState = .idle
    @Published public private(set) var isWanted = false
    @Published public private(set) var phase: XrayPhase = .loading
    /// Name and marks of every room in the scan, or of the running walk.
    @Published public private(set) var mappedRooms: [MappedRoom] = []
    @Published public private(set) var plan: HousePlan?
    @Published public private(set) var scannedAt: TimeInterval?
    /// True while the built-in sample home is shown. Every picture then says so.
    @Published public private(set) var simulated = false
    /// nil whenever the position is not known right now.
    @Published public private(set) var pose: XrayPose?
    @Published public private(set) var aim = XrayAim.none
    @Published public private(set) var live = LiveLayer()
    /// Instruction for the user while scanning or locating.
    @Published public private(set) var advice: Advice?
    /// The scan does not match what the LiDAR measures now.
    @Published public private(set) var mismatch = false
    @Published public private(set) var scannedFaces = 0
    /// ARKit has seen enough to recognise the place later.
    @Published public private(set) var mapReady = false
    /// Last failure, until the next action.
    @Published public private(set) var problem: Phrase?
    /// A walk from before the app was closed. `continueUnfinished()` goes on with it, `beginScan()` replaces it.
    @Published public private(set) var unfinished: UnfinishedWalk?
    /// Only the writing failed. After making room, `saveAgain()` does it without walking again.
    @Published public private(set) var canSaveAgain = false

    enum Drawing { case idle, preparing, ready(XrayRenderer), failed }
    /// The camera view needs it; made once, away from the main thread.
    @Published private(set) var drawing = Drawing.idle

    private let evidenceSubject = PassthroughSubject<Evidence, Never>()
    /// Never sends: a scan says nothing about this moment.
    public var evidence: AnyPublisher<Evidence, Never> { evidenceSubject.eraseToAnyPublisher() }
    private let planSubject = CurrentValueSubject<FloorPlan?, Never>(nil)
    public var floorPlan: AnyPublisher<FloorPlan?, Never> { planSubject.eraseToAnyPublisher() }

    // MARK: For the Link package

    /// The session behind the camera picture. This engine is its delegate; use `onFrame` to receive frames.
    public let session = ARSession()
    /// Every camera frame, on a background queue. Do not keep the frame.
    public nonisolated var onFrame: (@Sendable (ARFrame) -> Void)? {
        get { box.onFrame } set { box.onFrame = newValue }
    }
    /// The session, but only while its coordinates are known to be the scan's. Use this to mark points by hand.
    public var viewerSession: ARSession? { phase == .looking && pose != nil ? session : nil }
    /// The saved ARWorldMap (NSKeyedArchiver, secure coding). A second phone that starts its session with it as
    /// `initialWorldMap` shares this phone's coordinates. Read from disk each time; nil without a real scan.
    public var worldMapData: Data? { simulated || scannedAt == nil ? nil : store.loadWorldMap() }
    /// Called after a new scan was saved, with the same bytes as `worldMapData`.
    public var onWorldMapSaved: ((Data) -> Void)?

    public var rooms: [Room] { mappedRooms.map(\.room) }
    public var hasScan: Bool { scan != nil }
    /// The camera is open and must stay open, whatever `state` says: `.paused` can also mean "still finding its place".
    public var holdsHardware: Bool {
        switch phase {
        case .scanning, .saving, .locating, .looking: true
        // Until the draft of the walk has been taken from the running session.
        case .scanPaused: isClosing
        case .loading, .noScan, .map: false
        }
    }
    /// The marked room the phone is in, when both position and room are known.
    public var currentRoom: Room? { pose.flatMap { p in plan?.room(at: SIMD2(p.position.x, p.position.z)) } }

    public static var isSupported: Bool {
        ARWorldTrackingConfiguration.isSupported && ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    }

    // MARK: Private state

    private let store: ScanStore
    private var scan: RoomScan?
    let device = MTLCreateSystemDefaultDevice()
    private(set) var geometry: ScanGeometry?
    private(set) var wires: [WirePiece] = []
    private(set) var tracker = WindowTracker()
    private var alignment = AlignmentCheck()
    nonisolated let harvester: MeshHarvester
    private let delegateQueue = DispatchQueue(label: "xray.session", qos: .userInteractive)
    private nonisolated let box = SessionBox()
    private var locateStart: TimeInterval?
    private var badTrackingSince: TimeInterval?
    private var lightSamples: [Float] = []
    private var lastLight: TimeInterval = 0
    private var previewDue: TimeInterval = 0
    private var previewRunning = false
    /// Frames older than the newest `session.run` belong to another coordinate system.
    private var validFrom: TimeInterval = .infinity
    private var expiry: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var wantsLook = false
    private var walk = 0
    /// `stop()` came while the walk was being saved. ARKit still needs the camera for that; it is closed right after.
    private var stopWhenSaved = false
    /// iOS asked for memory during this walk: no drawn mesh and no plan preview until the next one.
    private var savesMemory = false
    /// Same for the drafts and the finished scan of one walk.
    private var walkID = UUID()
    /// The walk is being taken up again after the app was closed: the place must be found in this map first.
    private var draftMap: ARWorldMap?
    private var restoreTask: Task<Void, Never>?
    /// The world map of a finished walk that could not be written.
    private var unsaved: Data? { didSet { canSaveAgain = unsaved != nil } }
    @Published private var isClosing = false
    private var closing = 0
    /// Whoever waits for the draft that is being taken from the session. nil: none is.
    private var draftWaiters: [() -> Void]?
    private var draftedAt = -TimeInterval.infinity
    /// Replaced in tests: a simulator never gets hot.
    var thermalState: () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }

    /// Thread-safe pocket for what the session's delegate queue needs.
    private final class SessionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _onFrame: (@Sendable (ARFrame) -> Void)?
        private var _harvesting = false
        private var _last: TimeInterval = 0
        var onFrame: (@Sendable (ARFrame) -> Void)? {
            get { lock.withLock { _onFrame } } set { lock.withLock { _onFrame = newValue } }
        }
        var harvesting: Bool { get { lock.withLock { _harvesting } } set { lock.withLock { _harvesting = newValue } } }
        /// True at most ten times a second.
        func due(_ t: TimeInterval) -> Bool {
            lock.withLock { guard t - _last >= 0.098 || t < _last else { return false }; _last = t; return true }
        }
    }

    public convenience override init() { self.init(store: .standard) }

    public init(store: ScanStore) {
        self.store = store
        harvester = MeshHarvester(device: device)
        super.init()
        session.delegate = self
        session.delegateQueue = delegateQueue
        harvester.onChange = { [weak self] wires, faces in
            Task { @MainActor in
                guard let self, self.phase == .scanning || self.phase == .scanPaused else { return }
                self.wires = wires; self.scannedFaces = faces
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(memoryWarning),
                                               name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        // The camera still runs at this moment; in the background it no longer does.
        NotificationCenter.default.addObserver(self, selector: #selector(leavingScreen),
                                               name: UIApplication.willResignActiveNotification, object: nil)
        load(findsLeftovers: true)
    }

    // MARK: SensorEngine

    public func start() {
        stopWhenSaved = false
        isWanted = true
        if phase == .scanPaused { resumeScan() } else { look() }
    }

    public func stop() {
        wantsLook = false; isWanted = false
        if let restoreTask {
            restoreTask.cancel(); self.restoreTask = nil
            phase = scan == nil ? .noScan : .map
        }
        switch phase {
        case .scanning: pauseScan()
        case .locating, .looking: leaveCamera()
        case .saving: stopWhenSaved = true
        case .loading, .noScan, .map, .scanPaused: break
        }
        if case .unavailable = state { return }
        state = .idle
    }

    // MARK: Live layer

    /// Motion near a room, from another sensor. `level` as in `Evidence.motion`: 0.5 is that sensor's threshold.
    /// Shown as a tint of the room's floor and nothing else.
    public func setRoomMotion(roomID: UUID, level: Double, source: SensorKind, time: TimeInterval) {
        live.setMotion(room: roomID, level: level, source: source, time: time, now: Self.now)
        scheduleExpiry()
    }

    /// Everyone a camera node sees right now, in this scan's frame. Replaces the previous list.
    /// An outline is drawn only for subjects whose width is in `subjectWidths`; the others get a plain marker.
    public func show(_ subjects: [TrackedSubject]) {
        live.setSubjects(subjects, now: Self.now)
        scheduleExpiry()
    }

    /// Measured width in metres of each subject's box, by subject id. `TrackedSubject` has no field for it, and an
    /// outline normalised to its box has no proportions without it.
    public var subjectWidths: [UUID: Float] {
        get { live.widths } set { if live.widths != newValue { live.widths = newValue } }
    }
    /// Where the camera that sees the subjects stands, in the scan's frame. Mirrors outlines seen from the other side.
    public var subjectCamera: SIMD3<Float>? {
        get { live.camera } set { if live.camera != newValue { live.camera = newValue } }
    }

    private func scheduleExpiry() {
        expiry?.cancel()
        // One more publish after everything has faded, so views can stop their timers.
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(LiveLayer.tintLife + 0.2))
            guard !Task.isCancelled, let self else { return }
            self.live.clear()
        }
    }

    // MARK: Saved scan

    private func load(findsLeftovers: Bool = false) {
        let store = store
        prepare {
            if findsLeftovers { store.clean() }
            return try store.loadScan()
        }
        guard findsLeftovers else { return }
        Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { store.unfinishedWalk() }.value
            guard let self, !self.phase.isWalk else { return }
            if found == .lost {
                self.problem = Phrase("Yarım kalan tarama saklanamadı: uygulama, tarama bitmeden kapandı.",
                                      "The unfinished scan could not be kept: the app was closed before the scan was done.")
            } else { self.unfinished = found }
        }
    }

    /// Reads or computes a scan away from the main thread. A later call replaces an earlier one.
    private func prepare(_ source: @escaping @Sendable () throws -> RoomScan?) {
        loadTask?.cancel()
        restoreTask?.cancel(); restoreTask = nil
        phase = .loading
        let device = device
        loadTask = Task { [weak self] in
            let r = await Task.detached(priority: .userInitiated) { () -> Result<Prepared?, Error> in
                Result { try source().map { Prepared(scan: $0, device: device) } }
            }.value
            guard !Task.isCancelled, let self, self.phase == .loading else { return }
            switch r {
            case .success(let p?): self.adopt(p); self.phase = .map
            case .success(nil): self.phase = .noScan
            case .failure(let e):
                self.phase = .noScan
                self.problem = (e as? ScanCodec.Failure) == nil
                    ? Phrase("Kayıtlı tarama okunamadı. Telefonun kilidi açıkken uygulamayı yeniden aç.",
                             "The saved scan could not be read. Open the app again while the phone is unlocked.")
                    : Phrase("Kayıtlı tarama bozuk. Evi yeniden tara.", "The saved scan is damaged. Scan the home again.")
            }
            if self.wantsLook { self.wantsLook = false; self.look() }
        }
    }

    private struct Prepared: @unchecked Sendable {
        var scan: RoomScan
        var plan: HousePlan
        var geometry: ScanGeometry?
        init(scan: RoomScan, device: MTLDevice?) {
            self.scan = scan
            plan = PlanExtractor.plan(scan.mesh(), rooms: scan.rooms)
            geometry = device.flatMap { [plan] in ScanGeometry(device: $0, scan: scan, plan: plan) }
        }
    }

    private func adopt(_ p: Prepared) {
        scan = p.scan; plan = p.plan; geometry = p.geometry
        mappedRooms = p.scan.rooms; scannedAt = p.scan.scannedAt; simulated = p.scan.simulated
        planSubject.send(p.plan.shared(scannedAt: p.scan.scannedAt, simulated: p.scan.simulated))
    }

    private func dropScan() {
        scan = nil; plan = nil; geometry = nil; mappedRooms = []; scannedAt = nil; simulated = false
        planSubject.send(nil)
    }

    /// Demo mode: a computed two-room home, labelled as such on every picture. Not saved.
    public func loadSample() {
        guard !phase.isWalk else { return }
        leaveCamera()
        let time = Self.now
        prepare { SyntheticHome.sampleScan(at: time) }
    }

    /// Leaves demo mode and returns to the real scan, if there is one.
    public func unloadSample() {
        guard simulated || phase == .loading else { return }
        live.clear(); dropScan(); load()
    }

    public func deleteScan() {
        guard phase == .map, !simulated else { return }
        do { try store.delete(); dropScan(); unfinished = nil; phase = .noScan; problem = nil }
        catch { problem = Phrase("Tarama silinemedi. Yeniden dene.", "The scan could not be deleted. Try again.") }
    }

    public func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let i = mappedRooms.firstIndex(where: { $0.id == id }) else { return }
        mappedRooms[i].room.name = name
        if let r = plan?.regions.firstIndex(where: { $0.id == id }) { plan?.regions[r].room.name = name }
        guard phase != .scanning, phase != .scanPaused, var s = scan else { return }
        s.rooms = mappedRooms; scan = s
        if let plan { planSubject.send(plan.shared(scannedAt: s.scannedAt, simulated: s.simulated)) }
        guard !s.simulated else { return }
        let store = store
        Task { [weak self] in
            let ok = await Task.detached { (try? store.update(s)) != nil }.value
            if !ok { self?.problem = Phrase("Oda adı kaydedilemedi.", "The room name could not be saved.") }
        }
    }

    // MARK: Scanning

    private func cameraAllowed() -> Bool {
        #if targetEnvironment(simulator)
        state = .unavailable(Phrase("Simülatörde kamera yok, ev taranamaz.", "The simulator has no camera, so it cannot scan."))
        return false
        #else
        guard Self.isSupported else {
            state = .unavailable(Phrase("Bu telefonda LiDAR yok, ev taranamaz.", "This phone has no LiDAR, so it cannot scan.")); return false
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied: state = .unavailable(Self.cameraDenied); return false
        case .restricted: state = .unavailable(Phrase("Bu telefonda kamera kullanımı kısıtlı.", "Use of the camera is restricted on this phone.")); return false
        default: return true
        }
        #endif
    }

    static let cameraDenied = Phrase("Kamera izni kapalı. Ayarlar > Duvar > Kamera’yı aç.", "The camera is not allowed. Turn it on in Settings > Duvar > Camera.")
    static let tooHot = Phrase("Telefon çok ısındı, tarama durdu. Serin bir yere koy, soğuyunca devam et.",
                               "The phone is too hot, the scan has paused. Put it somewhere cool and go on when it has cooled down.")
    private static let paused = Phrase("Tarama duraklatıldı.", "The scan is paused.")
    private static let finding = Phrase("Yer aranıyor.", "Finding your place.")

    /// The same camera with the fewest pictures a second, but at least 30.
    private static func slower(_ usual: ARConfiguration.VideoFormat) -> ARConfiguration.VideoFormat {
        func shape(_ f: ARConfiguration.VideoFormat) -> CGFloat { f.imageResolution.width / f.imageResolution.height }
        return ARWorldTrackingConfiguration.supportedVideoFormats.filter {
            $0.captureDeviceType == usual.captureDeviceType && (30..<usual.framesPerSecond).contains($0.framesPerSecond)
                && $0.imageResolution.width <= usual.imageResolution.width && abs(shape($0) - shape(usual)) < 0.02
        }.min { ($0.framesPerSecond, -$0.imageResolution.width) < ($1.framesPerSecond, -$1.imageResolution.width) } ?? usual
    }

    private func scanConfiguration() -> ARWorldTrackingConfiguration {
        let c = ARWorldTrackingConfiguration()
        // A walk through a whole home heats the phone. The mesh comes from the LiDAR; fewer pictures are enough for it.
        c.videoFormat = Self.slower(c.videoFormat)
        c.sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) ? .meshWithClassification : .mesh
        c.environmentTexturing = .none
        c.planeDetection = []
        return c
    }

    /// Starts a new walk. The old scan is replaced only when the new one is saved.
    public func beginScan() {
        guard phase == .map || phase == .noScan || phase == .scanPaused, !simulated, cameraAllowed() else { return }
        isWanted = true
        resetWalk()
        let store = store
        harvester.afterwards { store.beginWalk() }
        box.harvesting = true
        phase = .scanning; state = .running
        UIApplication.shared.isIdleTimerDisabled = true
        validFrom = ProcessInfo.processInfo.systemUptime
        session.run(scanConfiguration(), options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
    }

    private func resetWalk() {
        problem = nil; advice = nil; mapReady = false; scannedFaces = 0; pose = nil; wires = []
        lightSamples = []; mappedRooms = []; plan = nil; previewDue = 0; mismatch = false
        walk += 1; walkID = UUID(); draftMap = nil; unsaved = nil; unfinished = nil; isClosing = false
        savesMemory = false
        harvester.reset()
    }

    /// Goes on with a walk from before the app was closed. The marks and the mesh are in the coordinates of its world map,
    /// so nothing new is added until ARKit has recognised the place.
    public func continueUnfinished() {
        guard case .draft? = unfinished, phase == .map || phase == .noScan, restoreTask == nil, !simulated, cameraAllowed() else { return }
        isWanted = true; problem = nil
        phase = .loading; state = .paused(Self.opening)
        let store = store
        restoreTask = Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { () -> Result<Draft?, Error> in
                Result { try store.loadDraft().map { d in
                    Draft(scan: d.scan, mesh: d.scan.mesh(), map: try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: d.worldMap))
                } }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.restoreTask = nil
            guard case .success(let draft?) = read, let map = draft.map else {
                self.phase = self.scan == nil ? .noScan : .map; self.state = .idle
                if case .failure(let e) = read, !(e is ScanCodec.Failure) {
                    self.problem = Phrase("Yarım kalan tarama şu an okunamadı. Yeniden dene.", "The unfinished scan could not be read right now. Try again.")
                } else {
                    self.discardUnfinished()
                    self.problem = Phrase("Yarım kalan tarama açılamadı. Evi yeniden tara.", "The unfinished scan could not be opened. Scan the home again.")
                }
                return
            }
            self.takeUp(draft.scan, draft.mesh, map)
        }
    }
    private struct Draft: @unchecked Sendable { var scan: RoomScan, mesh: ScanMesh, map: ARWorldMap? }

    func takeUp(_ draft: RoomScan, _ mesh: ScanMesh, _ map: ARWorldMap?) {
        resetWalk()
        walkID = draft.id; mappedRooms = draft.rooms; lightSamples = draft.light.map { [$0] } ?? []
        harvester.adopt(mesh)
        draftMap = map
        phase = .scanning
        UIApplication.shared.isIdleTimerDisabled = true
        if let map { findDraft(map) }
    }

    private func findDraft(_ map: ARWorldMap) {
        box.harvesting = false
        state = .paused(Self.finding); locateStart = nil
        advice = Advisor.relocalising(0, tracking: .starting, lightNow: nil, lightScan: lightSamples.first)
        let c = scanConfiguration()
        c.initialWorldMap = map
        validFrom = ProcessInfo.processInfo.systemUptime
        session.run(c, options: [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction])
    }

    public func discardUnfinished() {
        unfinished = nil
        let store = store
        harvester.afterwards { store.endWalk() }
    }

    public func pauseScan() {
        guard phase == .scanning else { return }
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .scanPaused; pose = nil; state = .paused(Self.paused)
        isClosing = true
        closing += 1
        let me = closing
        // The world map can only be taken from a running session. It must not hold the camera open for long, though.
        keepDraft { [weak self] in self?.finishClosing(me) }
        guard isClosing else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.finishClosing(me)
        }
    }
    private func finishClosing(_ me: Int) {
        guard isClosing, closing == me else { return }
        isClosing = false
        session.pause()
    }

    /// Takes the world map from the running session and writes it with everything scanned so far. `taken` runs as soon as
    /// the session is no longer needed.
    private func keepDraft(_ taken: @escaping () -> Void = {}) {
        // While an earlier draft is still being found again, that one is all there is.
        guard draftMap == nil, session.currentFrame != nil else { taken(); return }
        let now = ProcessInfo.processInfo.systemUptime, isUnderWay = draftWaiters != nil && now - draftedAt < 10
        draftWaiters = (draftWaiters ?? []) + [taken]
        if isUnderWay { return }
        draftedAt = now
        let me = walk, time = BackgroundTime()
        session.getCurrentWorldMap { [weak self] map, _ in
            let data = Self.archive(map)
            Task { @MainActor in
                guard let self else { time.end(); return }
                let waiters = self.draftWaiters ?? []
                self.draftWaiters = nil
                waiters.forEach { $0() }
                guard self.walk == me, self.phase != .saving, let data else { time.end(); return }
                self.writeDraft(worldMap: data) { time.end() }
            }
        }
    }

    func writeDraft(worldMap: Data, _ done: @escaping @Sendable () -> Void = {}) {
        let id = walkID, rooms = mappedRooms, light = medianLight, store = store, now = Self.now
        harvester.snapshot { mesh, voxel in
            // Without surfaces it would be nothing to go on with.
            if mesh.faces.count >= 200 {
                try? store.saveDraft(RoomScan(id: id, scannedAt: now, mesh: mesh, voxel: voxel, rooms: rooms, light: light), worldMap: worldMap)
            }
            done()
        }
    }

    /// Our own mesh format is saved next to the map; the anchors would only repeat it.
    private nonisolated static func archive(_ map: ARWorldMap?) -> Data? {
        map?.anchors = []
        return map.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
    }
    private var medianLight: Float? { lightSamples.isEmpty ? nil : lightSamples.sorted()[lightSamples.count / 2] }

    @objc private func leavingScreen() {
        // Pulling down the notifications counts as leaving, so not every time.
        guard phase == .scanning, ProcessInfo.processInfo.systemUptime - draftedAt > 5 else { return }
        keepDraft()
    }

    /// ARKit recognises the place again by itself once the phone points at something it already saw.
    public func resumeScan() {
        guard phase == .scanPaused else { return }
        guard thermalState() != .critical else { problem = Self.tooHot; return }
        guard cameraAllowed() else { return }
        isWanted = true; problem = nil; unsaved = nil; isClosing = false
        phase = .scanning; state = .running
        UIApplication.shared.isIdleTimerDisabled = true
        if let draftMap { findDraft(draftMap); return }
        validFrom = ProcessInfo.processInfo.systemUptime
        session.run(scanConfiguration(), options: [])
    }

    public func cancelScan() {
        guard phase == .scanning || phase == .scanPaused else { return }
        isWanted = false
        endWalk()
        discardUnfinished()
        if let s = scan {
            // Back to the scan that is still on disk.
            mappedRooms = s.rooms; phase = .loading; load()
        } else { mappedRooms = []; plan = nil; phase = .noScan }
        state = .idle
    }

    private func endWalk() {
        walk += 1
        box.harvesting = false
        session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
        harvester.reset()
        wires = []; pose = nil; advice = nil; draftMap = nil; unsaved = nil; isClosing = false
    }

    /// "Bu odadayım": the phone's position now belongs to this room. Repeat it in long or bent rooms.
    @discardableResult public func markRoom(_ room: Room) -> Bool {
        guard phase == .scanning else { return false }
        guard let pose else {
            problem = Phrase("Yer bir an kayboldu. Biraz bekle, odayı yeniden işaretle.", "The position was lost for a moment. Wait a little, then mark the room again.")
            return false
        }
        problem = nil
        if let i = mappedRooms.firstIndex(where: { $0.id == room.id }) { mappedRooms[i].marks.append(pose.position) }
        else { mappedRooms.append(MappedRoom(room: room, marks: [pose.position])) }
        previewDue = 0
        keepDraft()
        return true
    }
    public func removeMark(_ id: UUID) {
        guard phase == .scanning || phase == .scanPaused else { return }
        mappedRooms.removeAll { $0.id == id }; previewDue = 0
    }

    public func finishScan() {
        guard phase == .scanning, draftMap == nil else { return }
        phase = .saving; problem = nil; advice = nil; stopWhenSaved = false
        savingTime = BackgroundTime()
        let anchors = session.currentFrame?.anchors ?? []
        let me = walk
        session.getCurrentWorldMap { [weak self] map, _ in
            let data = Self.archive(map)
            Task { @MainActor in self?.save(worldMap: data, anchors: anchors, walk: me) }
        }
    }

    /// iOS gives an app that leaves the screen a moment to finish; held until the scan is on disk.
    private var savingTime: BackgroundTime? { didSet { oldValue?.end() } }

    /// After "no space": the walk is complete, only the writing is repeated.
    public func saveAgain() {
        guard phase == .scanPaused, let unsaved else { return }
        phase = .saving; problem = nil; stopWhenSaved = false
        savingTime = BackgroundTime()
        save(worldMap: unsaved, anchors: [])
    }

    func save(worldMap: Data?, anchors: [ARAnchor], walk me: Int? = nil) {
        let me = me ?? walk
        guard phase == .saving, walk == me else { return }
        guard let worldMap else {
            phase = .scanning; savingTime = nil
            problem = Phrase("Kayıt için yeterli ayrıntı yok. Başladığın odayı biraz daha dolaş, sonra yeniden bitir.",
                             "There is not enough detail to save. Walk a little more in the room where you started, then finish again.")
            // Nobody is on the screen any more: the camera closes and the walk waits to be resumed.
            if stopWhenSaved { stopWhenSaved = false; stop() }
            return
        }
        session.pause()
        let rooms = mappedRooms, store = store, device = device, time = Self.now, id = walkID, light = medianLight
        harvester.finish(anchors) { [weak self] mesh, voxel in
            var result: Prepared?, failure: Phrase?, canRepeat = false
            if mesh.faces.count < 200 {
                failure = Phrase("Tarama boş kaldı. Duvarları ve zemini göstererek yeniden tara.", "The scan is empty. Scan again and show the walls and the floor.")
            } else {
                let scan = RoomScan(id: id, scannedAt: time, mesh: mesh, voxel: voxel, rooms: rooms, light: light)
                do { try store.save(scan, worldMap: worldMap); result = Prepared(scan: scan, device: device) }
                catch {
                    canRepeat = true
                    failure = (error as? CocoaError)?.code == .fileWriteOutOfSpace
                        ? Phrase("Telefonda yer yok, tarama kaydedilemedi. Yer aç, uygulamayı kapatmadan dön ve yeniden kaydet.",
                                 "The phone is full, the scan could not be saved. Make room, come back without closing the app and save again.")
                        : Phrase("Tarama kaydedilemedi. Yeniden dene.", "The scan could not be saved. Try again.")
                }
            }
            Task { @MainActor in self?.saved(result, failure, canRepeat ? worldMap : nil, worldMap, walk: me) }
        }
    }

    private func saved(_ p: Prepared?, _ failure: Phrase?, _ unsaved: Data?, _ worldMap: Data, walk me: Int) {
        guard phase == .saving, walk == me else { return }
        savingTime = nil
        if let p {
            isWanted = false
            endWalk(); adopt(p)
            phase = .map; state = .idle
            onWorldMapSaved?(worldMap)
        } else {
            // The walk is still in memory: the user can go on or try again.
            UIApplication.shared.isIdleTimerDisabled = false
            self.unsaved = unsaved
            phase = .scanPaused; state = stopWhenSaved ? .idle : .paused(Self.paused); problem = failure
        }
    }

    // MARK: Looking

    /// Opens the camera and waits until ARKit recognises the scanned home.
    public func look() {
        isWanted = true
        if phase == .loading { wantsLook = restoreTask == nil; state = .paused(Self.opening); return }
        guard phase == .map || phase == .noScan else { return }
        guard let scan else { state = .paused(Phrase("Önce evi tara.", "Scan the home first.")); return }
        guard cameraAllowed(), !scan.simulated else { return }
        problem = nil
        let store = store
        validFrom = .infinity
        phase = .locating; state = .paused(Self.finding)
        advice = Advisor.relocalising(0, tracking: .starting, lightNow: nil, lightScan: scan.light)
        Task { [weak self] in
            let map = await Task.detached(priority: .userInitiated) { () -> SendableMap in
                SendableMap(map: store.loadWorldMap().flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: $0) })
            }.value.map
            guard let self, self.phase == .locating else { return }
            guard let map else {
                self.phase = .map; self.state = .idle
                self.problem = Phrase("Konum kaydı okunamadı. Evi yeniden tara.", "The saved position data could not be read. Scan the home again.")
                return
            }
            self.locate(map)
        }
    }
    private struct SendableMap: @unchecked Sendable { var map: ARWorldMap? }

    var isHot: Bool { thermalState().rawValue >= ProcessInfo.ThermalState.serious.rawValue }

    private func locate(_ map: ARWorldMap) {
        let c = ARWorldTrackingConfiguration()
        c.initialWorldMap = map
        c.environmentTexturing = .none
        if isHot { c.videoFormat = Self.slower(c.videoFormat) }
        // The floor, for marking points on it by hand when a second phone shares this frame.
        c.planeDetection = [.horizontal]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { c.frameSemantics = .sceneDepth }
        tracker.reset(); alignment.reset(); mismatch = false; aim = .none
        locateStart = nil; badTrackingSince = nil
        UIApplication.shared.isIdleTimerDisabled = true
        validFrom = ProcessInfo.processInfo.systemUptime
        session.run(c, options: [.resetTracking, .removeExistingAnchors])
    }

    /// After "Ev tanınmadı".
    public func retryLook() {
        if phase == .scanning, let draftMap { findDraft(draftMap); return }
        guard phase == .locating else { return }
        session.pause()
        phase = .map
        look()
    }

    /// Back to the map.
    public func closeCamera() { isWanted = false; leaveCamera() }

    private func leaveCamera() {
        guard phase == .locating || phase == .looking else { return }
        session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .map; state = .idle; pose = nil; advice = nil; aim = .none; mismatch = false
        locateStart = nil
        tracker.reset()
    }

    @objc private func memoryWarning() {
        guard phase.isWalk else { return }
        savesMemory = true
        wires = []
        harvester.dropWires()
        if phase == .scanning { problem = Phrase("Bellek doluyor, çizgiler kapatıldı. Taramayı şimdi bitir.", "Memory is running low, the lines were turned off. Finish the scan now.") }
    }

    var isDrawingReady: Bool { if case .ready = drawing { true } else { false } }
    /// Called when the screen opens, long before the camera view needs it.
    func prepareDrawing() {
        switch drawing { case .preparing, .ready: return; case .idle, .failed: break }
        guard let device else { drawing = .failed; return }
        drawing = .preparing
        Task { [weak self] in
            let made = await Task.detached(priority: .userInitiated) { try? XrayRenderer(device: device) }.value
            self?.drawing = made.map(Drawing.ready) ?? .failed
        }
    }

    private static let opening = Phrase("Tarama açılıyor.", "Opening the scan.")
    static var now: TimeInterval { Date().timeIntervalSinceReferenceDate }

    // MARK: Frames

    struct Tick: Sendable {
        /// Frame timestamp, seconds since boot.
        var time: TimeInterval
        var tracking: TrackingNow
        var transform: simd_float4x4
        var light: Float?
        var mapping: ARFrame.WorldMappingStatus
        var centreDepth: Float?
    }

    /// Ten times a second.
    func tick(_ t: Tick) {
        guard t.time >= validFrom else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let p = t.transform.columns.3, f = -t.transform.columns.2
        let here = XrayPose(position: SIMD3(p.x, p.y, p.z), forward: simd_normalize(SIMD3(f.x, f.y, f.z)), time: Self.now)
        switch phase {
        case .scanning:
            let heat = thermalState()
            // The walk and its draft stay; the camera and the LiDAR rest.
            if heat == .critical { pauseScan(); problem = Self.tooHot; return }
            if draftMap != nil {
                guard t.tracking == .normal else {
                    if locateStart == nil { locateStart = now }
                    let a = Advisor.relocalising(now - locateStart!, tracking: t.tracking, lightNow: t.light, lightScan: lightSamples.first)
                    if a != advice { advice = a }
                    return
                }
                // From here on this phone's coordinates are those of the draft. Surfaces from before are not.
                draftMap = nil; locateStart = nil; state = .running
                box.harvesting = true
                session.run(scanConfiguration(), options: [.resetSceneReconstruction])
            }
            pose = t.tracking == .normal ? here : nil
            let a = Advisor.scanning(tracking: t.tracking, light: t.light, isHot: heat == .serious)
            if a != advice { advice = a }
            let ready = t.mapping == .mapped || t.mapping == .extending
            if ready != mapReady { mapReady = ready }
            if let l = t.light, now - lastLight > 1 { lastLight = now; lightSamples.append(l) }
            preview(now)
        case .locating:
            if t.tracking == .normal {
                phase = .looking; state = .running; advice = nil; pose = here; locateStart = nil; badTrackingSince = nil
                return
            }
            if locateStart == nil { locateStart = now }
            let a = Advisor.relocalising(now - locateStart!, tracking: t.tracking, lightNow: t.light, lightScan: scan?.light)
            if a != advice { advice = a }
        case .looking:
            switch t.tracking {
            case .normal:
                badTrackingSince = nil; pose = here
                if advice != nil { advice = nil }
                if state != .running { state = .running }
            case .relocalising, .lost, .starting:
                phase = .locating; pose = nil; aim = .none; tracker.reset(); state = .paused(Self.finding)
            case .tooFast, .tooFewFeatures:
                if badTrackingSince == nil { badTrackingSince = now }
                // For a moment the position is still good; after that the picture would be a guess.
                if now - badTrackingSince! > 1 {
                    pose = nil; aim = .none
                    let a = Advisor.drifting(tooFast: t.tracking == .tooFast, light: t.light)
                    if a != advice { advice = a }
                    if state != .paused(a.hint) { state = .paused(a.hint) }
                }
            }
            if let pose {
                let flat = simd_length(SIMD2(pose.forward.x, pose.forward.z))
                alignment.add(live: t.centreDepth, expected: aim.wallDistance.map { $0 / max(flat, 0.35) })
                if alignment.mismatch != mismatch { mismatch = alignment.mismatch }
            }
        default: break
        }
    }

    /// The plan grows during the walk so the user sees what is still missing.
    private func preview(_ now: TimeInterval) {
        guard !previewRunning, !savesMemory, now >= previewDue, scannedFaces > 500 else { return }
        previewRunning = true
        let rooms = mappedRooms, me = walk
        harvester.preview { [weak self] mesh in
            let start = ProcessInfo.processInfo.systemUptime
            let plan = PlanExtractor.plan(mesh, rooms: rooms)
            let took = ProcessInfo.processInfo.systemUptime - start
            Task { @MainActor in
                guard let self else { return }
                self.previewRunning = false
                guard self.walk == me, self.phase == .scanning || self.phase == .scanPaused else { return }
                self.plan = plan
                self.previewDue = ProcessInfo.processInfo.systemUptime + max(3, took * 4)
            }
        }
    }

    /// Per picture: finds the wall in front and moves the window. Returns nil while the position is unknown.
    func aimWindow(eye: SIMD3<Float>, forward: SIMD3<Float>, tanHalfFov: SIMD2<Float>, time: TimeInterval) -> (WallWindow, Float)? {
        guard phase == .looking, pose != nil, let plan else { tracker.reset(); return nil }
        let o = SIMD2(eye.x, eye.z), d = SIMD2(forward.x, forward.z)
        var target: WallWindow?
        var next = XrayAim.none
        if let hit = WallFinder.find(plan, from: o, towards: d) {
            let b = WallFinder.behind(plan, hit, towards: d)
            next = XrayAim(wallDistance: hit.distance, roomBehind: b.roomID, scannedBehind: b.covered > 0.15)
            if next.scannedBehind {
                target = WallWindow.fitted(hit: hit, aim: forward, eye: eye, tanHalfFov: tanHalfFov,
                                           floorY: plan.floorY, ceilingY: plan.ceilingY)
            }
        }
        tracker.update(target, at: time)
        pendingAim = next
        return tracker.window.map { ($0, tracker.openness) }
    }
    private var pendingAim = XrayAim.none
    private var aimPublished: TimeInterval = 0
    /// Called by the camera view after drawing; publishes at most ten times a second.
    func publishAim(at t: TimeInterval) {
        guard phase == .looking, t - aimPublished >= 0.1 || t < aimPublished, pendingAim != aim else { return }
        aimPublished = t; aim = pendingAim
    }
}

#if DEBUG
extension XrayEngine {
    /// Puts the screen into a state for layout checks on the simulator, where no camera exists.
    func layoutCheck(_ phase: XrayPhase, advice: Advice? = nil, aim: XrayAim = .none, pose: XrayPose? = nil, mapReady: Bool = false) {
        self.phase = phase; self.advice = advice; self.aim = aim; self.pose = pose; self.mapReady = mapReady; scannedFaces = 9000
    }
    /// Frames count from now on, as after `session.run`.
    func advance() { validFrom = 0 }
}
#endif

// MARK: ARSessionDelegate

extension XrayEngine: ARSessionDelegate {
    private nonisolated static func tracking(_ s: ARCamera.TrackingState) -> TrackingNow {
        switch s {
        case .normal: .normal
        case .notAvailable: .lost
        case .limited(.initializing): .starting
        case .limited(.relocalizing): .relocalising
        case .limited(.excessiveMotion): .tooFast
        case .limited(.insufficientFeatures): .tooFewFeatures
        case .limited: .tooFewFeatures
        }
    }

    public nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        box.onFrame?(frame)
        guard box.due(frame.timestamp) else { return }
        let t = Tick(time: frame.timestamp, tracking: Self.tracking(frame.camera.trackingState), transform: frame.camera.transform,
                     light: frame.lightEstimate.map { Float($0.ambientIntensity) }, mapping: frame.worldMappingStatus,
                     centreDepth: frame.sceneDepth.flatMap(Self.centre))
        Task { @MainActor [weak self] in self?.tick(t) }
    }

    /// Median of a small patch in the middle of the depth image, ignoring low-confidence pixels.
    private nonisolated static func centre(_ d: ARDepthData) -> Float? {
        let map = d.depthMap
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let conf = d.confidenceMap
        if let conf { CVPixelBufferLockBaseAddress(conf, .readOnly) }
        defer { if let conf { CVPixelBufferUnlockBaseAddress(conf, .readOnly) } }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), row = CVPixelBufferGetBytesPerRow(map)
        var v: [Float] = []
        for y in (h / 2 - 4)...(h / 2 + 4) {
            for x in (w / 2 - 4)...(w / 2 + 4) {
                if let conf, let c = CVPixelBufferGetBaseAddress(conf),
                   c.load(fromByteOffset: y * CVPixelBufferGetBytesPerRow(conf) + x, as: UInt8.self) < UInt8(ARConfidenceLevel.medium.rawValue) { continue }
                let z = base.load(fromByteOffset: y * row + x * 4, as: Float32.self)
                if z.isFinite, z > 0 { v.append(z) }
            }
        }
        guard v.count > 20 else { return nil }
        return v.sorted()[v.count / 2]
    }

    public nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { collect(anchors) }
    public nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { collect(anchors) }
    private nonisolated func collect(_ anchors: [ARAnchor]) {
        guard box.harvesting else { return }
        harvester.update(anchors)
    }
    public nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        guard box.harvesting else { return }
        harvester.remove(anchors)
    }

    public nonisolated func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }

    public nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pose = nil; self.aim = .none; self.tracker.reset()
            if self.phase == .looking { self.phase = .locating }
            if self.phase == .scanning || self.phase == .locating {
                self.state = .paused(Phrase("Kamera başka bir uygulamada.", "Another app is using the camera."))
                self.advice = Advice(Phrase("Kamera durdu", "The camera stopped"),
                                     Phrase("Uygulamaya dön ve telefonu odaya tut.", "Come back to the app and point the phone at the room."))
            }
        }
    }
    public nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.locateStart = nil
            if self.phase == .scanning { self.state = self.draftMap == nil ? .running : .paused(Self.finding) }
            if self.phase == .locating { self.state = .paused(Self.finding) }
        }
    }

    public nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let code = (error as? ARError)?.code
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch self.phase {
            case .scanning: self.pauseScan()
            case .locating, .looking: self.leaveCamera()
            default: return
            }
            switch code {
            case .cameraUnauthorized?:
                // Nothing was scanned yet when permission is refused at the first start.
                if self.phase == .scanPaused, self.draftMap == nil, self.scannedFaces == 0 { self.cancelScan() }
                self.state = .unavailable(Self.cameraDenied)
            case .sensorUnavailable?, .sensorFailed?:
                self.problem = Phrase("Kamera şu an kullanılamıyor. Kamerayı kullanan uygulamayı kapat.", "The camera is not available right now. Close the app that is using it.")
            case .invalidWorldMap?:
                self.problem = Phrase("Konum kaydı bu iOS sürümünde açılmadı. Evi yeniden tara.", "The saved position data did not open in this iOS version. Scan the home again.")
            default: self.problem = Phrase("Konum takibi durdu. Yeniden dene.", "Position tracking stopped. Try again.")
            }
        }
    }
}
#endif
