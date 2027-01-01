#if os(iOS)
import SwiftUI
import Combine
import ARKit
import RadarKit
import LinkCore

public enum LinkRole: String, Sendable, CaseIterable {
    /// The phone in your hand.
    case viewer
    /// The phone left in the other room.
    case node
}

/// The viewer's AR camera as the shell sees it right now.
public struct ViewerWorld {
    /// Nil while the camera is off.
    public var session: ARSession?
    /// The session's coordinates are the scan's. Before that a marked point would mean nothing.
    public var isAligned: Bool
    /// What the user should do until then.
    public var advice: Phrase?
    public init(session: ARSession?, isAligned: Bool, advice: Phrase?) {
        self.session = session; self.isAligned = isAligned; self.advice = advice
    }
}

/// Viewer side of the two-phone mode. Everything it publishes was measured by the other phone's camera.
@MainActor public final class LinkEngine: SensorEngine {
    public let kind: SensorKind = .camera
    @Published public private(set) var state: SensorState = .idle
    @Published public private(set) var isWanted = false
    private let subject = PassthroughSubject<Evidence, Never>()
    public var evidence: AnyPublisher<Evidence, Never> { subject.eraseToAnyPublisher() }

    // MARK: For the shell

    /// Subjects in the viewer's own AR world, ready to draw over the wall. Empty until the two phones agree on a
    /// common origin, so nothing is ever drawn in the wrong place.
    @Published public private(set) var subjects: [TrackedSubject] = []
    /// Measured box width in metres per subject; outline x is normalised to it. No entry: not measured.
    @Published public private(set) var subjectWidths: [UUID: Float] = [:]
    /// Where the room phone stands in the viewer's AR world and where it looks (x, z). An outline is what is seen from
    /// there: its +x is the room phone's right.
    @Published public private(set) var sharedCamera: (position: SIMD3<Float>, heading: SIMD2<Float>)?
    /// Newest frame in the room phone's own coordinates; for plans that do not need the viewer's AR world.
    @Published public private(set) var roomFrame: SubjectFrame?

    @Published public private(set) var role: LinkRole? = UserDefaults.standard.string(forKey: "link.role").flatMap(LinkRole.init)
    /// Room this evidence belongs to.
    public var roomID: UUID?
    /// Name the user gave the connected room phone; nil while not connected or when it was not named.
    @Published public private(set) var connectedRoom: String?
    public var isPaired: Bool { pairing != nil }
    /// This phone has a real scan. Without one there is nothing to line up with, and the screen says so.
    @Published public var viewerHasScan = false { didSet { if viewerHasScan != oldValue { identifyScan() } } }
    /// Returns the viewer's current ARWorldMap, archived with NSKeyedArchiver (secure coding). It must come from the
    /// same AR session whose world the subjects will be drawn in.
    public var worldMapProvider: (() async throws -> Data)?
    /// Turns the viewer's AR camera on and off while floor points are marked by hand.
    public var onViewerCameraWanted: ((Bool) -> Void)?
    public var viewerWorldProvider: (() -> ViewerWorld?)?
    /// Called before this phone becomes the room phone and opens its camera; stop other sensors here.
    public var onNodeWillStart: (() -> Void)?

    /// The viewer's AR world got a new origin: earlier alignment no longer holds.
    /// If the scan turns out to be the same one as before, the agreement is found again.
    public func viewerWorldDidReset() {
        gate.reset(); viewerPoints = []; pendingMapID = nil; alignment = .none; clearShared()
        watch.isDeclined = false
        identifyScan()
    }

    // MARK: For the screen

    enum Alignment: Equatable {
        case none, sendingMap(Double), waitingForRoomPhone
        /// The room phone restarted and looks for its place in the map it has kept.
        case searching
        case mark, done(manual: Bool), failed(Phrase)
    }
    @Published private(set) var phase: LinkViewer.Phase?
    @Published private(set) var status: NodeStatus?
    @Published private(set) var nodes: [DiscoveredNode] = []
    @Published private(set) var memory = PairingMemory(saved: ViewerPairing.load())
    var pairing: ViewerPairing? { memory.current }
    @Published private(set) var isPairing = false
    @Published private(set) var isNetworkDenied = false
    /// The paired room phone is not there, but another one is waiting for its code.
    @Published private(set) var otherPhoneFound = false
    @Published private(set) var alignment: Alignment = .none
    @Published private(set) var viewerPoints: [SIMD3<Float>] = []
    @Published private(set) var roomPoints: (epoch: UUID, points: [SIMD3<Float>])?

    private var isStarted = false
    private var browser: LinkBrowser?
    private var viewer: LinkViewer?
    private var viewerEndpoint: DiscoveredNode?
    private var generation = 0
    private var gate = SpatialGate()
    private var watch = AlignmentWatch()
    private var scanRequest = 0
    private var sightings = SightingMemory()
    private var others = OtherPhoneWatch()
    private var otherVersionFound = false
    /// Which room phone the current alignment was made with.
    private var alignedNode: UUID?
    private var pendingMapID: UUID?
    private var timer: Timer?
    // `Uptime`: a clock that is set back must not stop the picture.
    private var lastEvidence: TimeInterval = 0
    private var lastFrameShown: TimeInterval = 0
    private var background: AnyCancellable?
    private var wasSuspended = false

    public init() {
        watch.remembered = .load()
        background = NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification).map { _ in true }
            .merge(with: NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification).map { _ in false })
            .sink { [weak self] entered in MainActor.assumeIsolated { self?.appMoved(toBackground: entered) } }
    }

    /// Starts looking for the paired room phone. On a phone set up as the room phone this does nothing visible: the
    /// camera there is only ever started from its own screen.
    public func start() {
        isWanted = true; wasSuspended = false
        guard !isStarted else { return }
        isStarted = true
        guard role != .node else { refresh(); return }
        // A refusal from last time does not keep a pairing that once worked from being tried once more.
        if memory.refusal != nil { memory.retry() }
        startBrowsing()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        refresh()
    }

    public func stop() {
        isWanted = false; isStarted = false; wasSuspended = false
        halt()
        state = .idle
    }

    func choose(_ role: LinkRole?) {
        stop()
        self.role = role
        UserDefaults.standard.set(role?.rawValue, forKey: "link.role")
        // The room phone has nothing to start here: its camera opens only from its own button.
        if role == .viewer { start() }
    }

    func pair(with node: DiscoveredNode, code: PairingCode) {
        isPairing = true; phase = .connecting
        Task {
            let key = await Task.detached { PairingKey.derive(code: code, salt: node.salt) }.value
            isPairing = false
            guard isStarted else { return }
            let pairing = ViewerPairing(nodeID: node.id, salt: node.salt, key: key, roomName: "")
            // Stored only after the room phone accepted it; until then the old pairing stays.
            memory.propose(pairing)
            connect(to: node, pairing: pairing)
        }
    }

    func unpair() {
        ViewerPairing.forget()
        memory = PairingMemory(saved: nil)
        cancelAlignment(); watch.isDeclined = false; alignedNode = nil
        disconnect()
        refresh()
    }

    /// Tries the saved pairing again after it was refused.
    func retrySaved() {
        memory.retry()
        disconnect()
        discovered(nodes)
        refresh()
    }

    var isConnected: Bool { if case .connected = phase { true } else { false } }

    func sendMap() {
        guard let worldMapProvider, isConnected else { return }
        gate.reset(); clearShared()
        alignment = .sendingMap(0)
        let current = generation
        Task {
            do {
                let data = try await worldMapProvider()
                let map = try await Task.detached(priority: .userInitiated) { try OutgoingMap(data) }.value
                // Another connection, or the user changed his mind meanwhile.
                guard current == generation, alignment == .sendingMap(0), let viewer else { return }
                pendingMapID = map.id
                viewer.send(map)
            } catch {
                guard current == generation, alignment == .sendingMap(0) else { return }
                alignment = .failed(error is WireError ? Self.tooLarge
                    : Phrase("Tarama okunamadı. Röntgen ekranında evi yeniden tara.", "The scan could not be read. Scan the home again on the X-ray screen."))
            }
        }
    }

    func beginMarking() {
        cancelAlignment()
        roomPoints = nil
        alignment = .mark
        viewer?.requestFloorPoints()
    }

    func addViewerPoint(_ point: SIMD3<Float>) {
        if viewerPoints.count >= 2 { viewerPoints = [] }
        viewerPoints.append(point)
        solveIfReady()
    }

    func cancelAlignment() {
        gate.reset(); viewerPoints = []; pendingMapID = nil; alignment = .none; clearShared()
        ManualAgreement.forget()
        watch.remembered = nil; watch.isDeclined = true
    }

    // MARK: Private

    private static let tooLarge = Phrase("Tarama gönderilemeyecek kadar büyük. İki nokta ile eşle.", "The scan is too large to send. Align with two points.")

    private func appMoved(toBackground: Bool) {
        if toBackground, isStarted { wasSuspended = true; isStarted = false; halt(); state = .paused(Phrase("Uygulama arka planda", "The app is in the background")) }
        else if !toBackground, wasSuspended { wasSuspended = false; start() }
    }

    private func halt() {
        timer?.invalidate(); timer = nil
        browser?.stop(); browser = nil
        nodes = []; otherVersionFound = false; otherPhoneFound = false; others = OtherPhoneWatch()
        disconnect()
    }

    private func disconnect() {
        generation += 1
        viewer?.stop(); viewer = nil; viewerEndpoint = nil
        phase = nil; status = nil; roomFrame = nil; connectedRoom = nil
        if case .sendingMap = alignment { alignment = .none }
        watch.interrupted(); sightings = SightingMemory()
        clearShared()
    }

    private func clearShared() {
        if !subjects.isEmpty { subjects = [] }
        if !subjectWidths.isEmpty { subjectWidths = [:] }
        if sharedCamera != nil { sharedCamera = nil }
    }

    private func startBrowsing() {
        let browser = LinkBrowser(
            onNodes: { [weak self] nodes, otherVersion in Task { @MainActor in self?.otherVersionFound = otherVersion; self?.discovered(nodes) } },
            onProblem: { [weak self] problem in Task { @MainActor in self?.isNetworkDenied = problem == .localNetworkDenied; self?.refresh() } })
        self.browser = browser
        browser.start()
    }

    private func discovered(_ found: [DiscoveredNode]) {
        guard isStarted else { return }
        if nodes != found { nodes = found }
        guard let pairing, !isPairing, let node = memory.target(among: found.filter { $0.id == pairing.nodeID && $0.salt == pairing.salt }) else { return }
        // A room phone that restarted may be announced under a new address.
        if viewer == nil || (!isConnected && node.endpoint != viewerEndpoint?.endpoint) { connect(to: node, pairing: pairing) }
    }

    /// The room phone made a new code since we paired: it is announced, but no longer with the salt we know.
    var needsNewCode: Bool {
        guard let pairing, !isConnected else { return false }
        let same = nodes.filter { $0.id == pairing.nodeID }
        return !same.isEmpty && !same.contains { $0.salt == pairing.salt }
    }

    private func connect(to node: DiscoveredNode, pairing: ViewerPairing) {
        disconnect()
        let current = generation
        let viewer = LinkViewer(endpoint: node.endpoint, key: pairing.key, deviceID: DeviceIdentity.id, name: UIDevice.current.name) { [weak self] event in
            Task { @MainActor in if let self, self.generation == current { self.handle(event) } }
        }
        self.viewer = viewer; viewerEndpoint = node
        phase = .connecting
        viewer.start()
        refresh()
    }

    private func handle(_ event: LinkViewer.Event) {
        switch event {
        case .phase(let phase):
            self.phase = phase
            switch phase {
            case .connected(let name):
                connectedRoom = name.isEmpty ? nil : name
                memory.accepted { $0.roomName = name }?.save()
                if let node = pairing?.nodeID, node != alignedNode {
                    // What was agreed with another room phone says nothing about this one.
                    if alignedNode != nil { gate.reset(); alignment = .none }
                    alignedNode = node
                }
                if watch.scan == nil { identifyScan() }
            case .wrongCode:
                memory.refused(by: viewerEndpoint?.endpoint)
                dropLive()
                // Anybody can announce the same room phone; if there is another one, it may be the real one.
                discovered(nodes)
            default: dropLive()
            }
        case .status(let status): if self.status != status { self.status = status }
        case .frame(let frame): show(frame)
        case .mapProgress(let id, let fraction): if id == pendingMapID { alignment = .sendingMap(fraction) }
        case .mapResult(let id, let outcome):
            guard id == pendingMapID else { return }
            pendingMapID = nil
            switch outcome {
            case .accepted:
                gate.acceptMap(id); alignment = .waitingForRoomPhone
                watch.isDeclined = false; watch.interrupted()
            case .tooLarge: alignment = .failed(Self.tooLarge)
            case .corrupted, .unreadable: alignment = .failed(Phrase("Tarama ulaşmadı. Yeniden gönder.", "The scan did not arrive. Send it again."))
            }
        case .floorPoints(let epoch, let points):
            roomPoints = points.count == 2 ? (epoch, points) : nil
            if points.isEmpty, gate.manual != nil {
                gate.dropManual(); clearShared()
                alignment = .failed(Phrase("Oda telefonunun yeri değişti. Yeniden eşle.", "The room phone lost its place. Align again."))
            }
            solveIfReady()
        }
        refresh()
    }

    private func dropLive() { status = nil; roomFrame = nil; connectedRoom = nil; clearShared() }

    private func show(_ frame: SubjectFrame) {
        let now = Date().timeIntervalSinceReferenceDate, uptime = Uptime.now
        sightings.add(frame)
        // The link may deliver a burst after a hiccup; the screen gets at most ten a second.
        guard uptime - lastFrameShown >= 0.095 else { return }
        lastFrameShown = uptime
        let frame = ViewerReading.fresh(frame, now: now)
        roomFrame = frame
        followAlignment(frame, uptime: uptime)
        if let shared = gate.shared(frame) {
            subjects = shared.subjects.map(\.tracked)
            subjectWidths = Dictionary(shared.subjects.compactMap { item in item.width.map { (item.id, $0) } }, uniquingKeysWith: { $1 })
            sharedCamera = (shared.cameraPosition, shared.cameraHeading)
            if alignment == .waitingForRoomPhone || alignment == .searching { alignment = .done(manual: false) }
        } else { clearShared() }
        if let status, uptime - lastEvidence >= 0.5 {
            lastEvidence = uptime
            ViewerReading.evidence(for: frame, status: status, now: now, roomID: roomID, steady: sightings.steady).forEach(subject.send)
        }
    }

    /// Either phone may have been restarted since the two agreed on one origin.
    private func followAlignment(_ frame: SubjectFrame, uptime: TimeInterval) {
        let reliesOnMap: Bool
        switch alignment {
        case .sendingMap, .mark: return
        case .waitingForRoomPhone, .searching, .done(manual: false): reliesOnMap = true
        case .none, .failed, .done(manual: true): reliesOnMap = false
        }
        switch watch.look(at: frame.space, position: status?.position, gate: gate, reliesOnMap: reliesOnMap, now: uptime) {
        case .nothing: break
        case .recognised(let id): gate.acceptMap(id); alignment = .done(manual: false)
        case .agreed(let a): gate.setManual(a.alignment, epoch: a.epoch); alignment = .done(manual: true)
        case .searching: if alignment == .done(manual: false) { alignment = .searching }
        case .lost:
            gate.reset()
            alignment = .failed(Phrase("Oda telefonu yeniden başladı. Taramayı yeniden gönder.", "The room phone has restarted. Send the scan again."))
        }
    }

    /// Reads which scan this phone has, to recognise a room phone that already stands in it.
    private func identifyScan() {
        scanRequest += 1
        watch.scan = nil
        guard viewerHasScan, isConnected, let worldMapProvider else { return }
        let request = scanRequest
        Task {
            guard let data = try? await worldMapProvider() else { return }
            let id = await Task.detached(priority: .utility) { MapOffer.id(for: data) }.value
            guard request == scanRequest else { return }
            watch.scan = id
            rememberManual()
        }
    }

    private func rememberManual() {
        guard let scan = watch.scan, let manual = gate.manual else { return }
        let agreement = ManualAgreement(scan: scan, epoch: manual.epoch, alignment: manual.alignment)
        guard agreement != watch.remembered else { return }
        watch.remembered = agreement
        agreement.save()
    }

    private func solveIfReady() {
        guard alignment == .mark, viewerPoints.count == 2, let roomPoints else { return }
        switch WorldAlignment.solve(from: roomPoints.points, to: viewerPoints) {
        case .success(let solved):
            gate.setManual(solved, epoch: roomPoints.epoch); alignment = .done(manual: true)
            watch.isDeclined = false
            rememberManual()
        case .failure(.tooClose), .failure(.needsTwoPoints):
            alignment = .failed(Phrase("Noktalar birbirine çok yakın. En az bir metre arayla seç.", "The points are too close together. Choose them at least one metre apart."))
        case .failure(.mismatch):
            alignment = .failed(Phrase("İki telefondaki noktalar uyuşmuyor. Aynı noktaları aynı sırayla işaretle.",
                                       "The points on the two phones do not match. Mark the same points in the same order."))
        }
    }

    private func refresh() {
        guard isStarted else { return }
        let other = role != .node && others.isWaiting(paired: pairing?.nodeID, announced: nodes.map(\.id), isConnected: isConnected, now: Uptime.now)
        if other != otherPhoneFound { otherPhoneFound = other }
        let next: SensorState
        if role == .node { next = .paused(Phrase("Bu telefon oda telefonu olarak ayarlı", "This phone is set up as the room phone")) }
        else if isNetworkDenied { next = .unavailable(ViewerReading.networkDenied) }
        else if nodes.isEmpty, otherVersionFound, !isConnected { next = .paused(ViewerReading.otherVersion) }
        else if needsNewCode, memory.refusal != .newCode {
            next = .paused(Phrase("Oda telefonunun kodu değişti, yeni kodu gir", "The room phone has a new code. Enter it"))
        }
        else if otherPhoneFound, memory.refusal == nil { next = .paused(Phrase("Başka bir oda telefonu bulundu. Kodunu gir", "Another room phone was found. Enter its code")) }
        else if pairing == nil, memory.refusal == nil { next = .paused(Phrase("Önce oda telefonuyla eşleştir", "Pair with the room phone first")) }
        else {
            let now = Date().timeIntervalSinceReferenceDate
            next = ViewerReading.state(phase: phase, status: status, frameAge: roomFrame.map { now - $0.time },
                                       refusedSaved: memory.refusal == .saved)
            // Subjects age even when no new frame arrives.
            if let frame = roomFrame {
                let fresh = ViewerReading.fresh(frame, now: now)
                if fresh != frame { roomFrame = fresh }
                if subjects.contains(where: { now - $0.time > ViewerReading.subjectLifetime }) { subjects.removeAll { now - $0.time > ViewerReading.subjectLifetime } }
            }
        }
        if next != state { state = next }
    }
}
#endif
