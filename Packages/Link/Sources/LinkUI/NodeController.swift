#if os(iOS)
import SwiftUI
import ARKit
import AVFoundation
import RadarKit
import LinkCore

/// Runs the room phone. Lives and dies with its screen: no background mode, no hidden start.
@MainActor final class NodeController: ObservableObject {
    enum Phase: Equatable { case off, preparing, running, blocked(Phrase) }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var status = NodeStatus()
    @Published private(set) var code: PairingCode?
    /// nil while nobody is connected; empty when the other phone has no name.
    @Published private(set) var viewerName: String?
    /// Problem with the network side, for the person in front of this phone.
    @Published private(set) var notice: Phrase?
    @Published private(set) var mapProgress: Double?
    @Published private(set) var preview: CGImage?
    @Published private(set) var markedPoints: [SIMD3<Float>] = []
    @Published private(set) var viewerWantsPoints = false
    @Published private(set) var markProblem: Phrase?
    @Published private(set) var seenCount = 0
    @Published var roomName: String { didSet { UserDefaults.standard.set(roomName, forKey: "link.roomName") } }

    var onWillStart: () -> Void = {}

    private let camera = NodeCamera()
    private var link: LinkNode?
    private var receivedMap: (id: UUID, value: ARWorldMap)?
    private let maps = RoomMapStore.standard
    /// One file, one queue: a map that is dropped while it is being written does not come back.
    private let disk = DispatchQueue(label: "wallradar.node.map", qos: .userInitiated)
    private var epoch: UUID?
    private var generation = 0
    private var isSuspended = false
    private var lastSeenUpdate = Date.distantPast

    init() { roomName = UserDefaults.standard.string(forKey: "link.roomName") ?? "" }

    func start() {
        guard phase == .off || isBlocked else { return }
        generation += 1
        let current = generation
        phase = .preparing; notice = nil
        onWillStart()
        Task {
            guard NodeCamera.isSupported else { phase = .blocked(Phrase("Bu telefon oda telefonu olamaz: konum izleme desteklenmiyor.", "This phone cannot be a room phone: it does not support position tracking.")); return }
            guard await AVCaptureDevice.requestAccess(for: .video) else { phase = .blocked(Self.cameraDenied); return }
            let pairing = NodePairing.loadOrCreate()
            let key = await Task.detached { PairingKey.derive(code: pairing.code, salt: pairing.salt) }.value
            let kept = receivedMap == nil ? await storedMap() : nil
            guard current == generation, phase == .preparing else { return }
            if let kept { receivedMap = kept }
            code = pairing.code
            openLink(pairing, key: key)
            // After a restart: recognise the room again without asking for the scan once more.
            camera.start(cameraHandlers(for: link), map: receivedMap)
            UIApplication.shared.isIdleTimerDisabled = true
            phase = .running
        }
    }

    func stop() {
        generation += 1; isSuspended = false
        // Its file stays for the next start.
        receivedMap = nil
        shutDown()
        phase = .off
    }

    /// The app is leaving the screen. Camera and link stop; they come back only when this screen is visible again.
    func suspend() {
        guard phase == .running || phase == .preparing else { return }
        generation += 1; isSuspended = true
        shutDown()
        phase = .off
    }

    func resume() { if isSuspended { isSuspended = false; start() } }

    /// Every phone paired with the old code is shut out.
    func makeNewCode() {
        guard phase == .running else { return }
        NodePairing.forget()
        forgetMap()
        stop(); start()
    }

    func setPreview(_ on: Bool) { camera.setPreview(on); if !on { preview = nil } }

    /// Forget the received map and use this phone's own origin, for aligning with two points.
    func dropMap() { forgetMap(); camera.use(map: nil, id: nil) }

    /// The plan of the home does not stay on a phone that is no longer its room phone.
    func forgetMap() {
        receivedMap = nil
        disk.async { [maps] in maps.delete() }
    }

    private func storedMap() async -> (id: UUID, value: ARWorldMap)? {
        await withCheckedContinuation { continuation in
            disk.async { [maps] in
                guard let kept = maps.load() else { continuation.resume(returning: nil); return }
                let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: kept.map)
                // From another iOS version, for example. The viewer will ask for it to be sent again.
                if map == nil { maps.delete() }
                continuation.resume(returning: map.map { (kept.id, $0) })
            }
        }
    }

    static let cameraDenied = Phrase("Kamera izni kapalı. Ayarlar > Duvar bölümünden aç.", "The camera is not allowed. Turn it on in Settings > Duvar.")

    func markPoint() {
        Task {
            switch await camera.markFloorPoint() {
            case .success(let mark):
                if mark.epoch != epoch || markedPoints.count >= 2 { markedPoints = [] }
                epoch = mark.epoch
                markedPoints.append(mark.point)
                markProblem = nil
                if markedPoints.count == 2 { link?.sendFloorPoints(markedPoints, epoch: mark.epoch); viewerWantsPoints = false }
            case .failure(let problem): markProblem = problem.advice
            }
        }
    }

    func clearPoints() {
        markedPoints = []; markProblem = nil
        if let epoch { link?.sendFloorPoints([], epoch: epoch) }
    }

    private var isBlocked: Bool { if case .blocked = phase { true } else { false } }

    private func shutDown() {
        camera.stop()
        link?.stop(); link = nil
        UIApplication.shared.isIdleTimerDisabled = false
        viewerName = nil; mapProgress = nil; preview = nil; markedPoints = []; viewerWantsPoints = false; seenCount = 0; notice = nil
        status = NodeStatus()
    }

    private func openLink(_ pairing: NodePairing, key: Data) {
        let name = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = generation
        let link = LinkNode(configuration: .init(name: name, deviceID: DeviceIdentity.id, key: key, salt: pairing.salt)) { [weak self] event in
            Task { @MainActor in if let self, self.generation == current { self.handle(event) } }
        }
        self.link = link
        link.start()
    }

    private func cameraHandlers(for link: LinkNode?) -> NodeCamera.Handlers {
        let current = generation
        var camera = NodeCamera.Handlers()
        // Measurements go straight from the camera queue to the link; the screen follows at its own pace.
        camera.onFrame = { [weak self] frame in
            link?.send(frame)
            let count = frame.subjects.count + frame.unplaced.count
            Task { @MainActor in if let self, self.generation == current { self.show(count) } }
        }
        camera.onStatus = { [weak self] status in
            link?.send(status)
            Task { @MainActor in if let self, self.generation == current, self.status != status { self.status = status } }
        }
        camera.onNewEpoch = { [weak self] epoch in
            link?.sendFloorPoints([], epoch: epoch)
            Task { @MainActor in if let self, self.generation == current { self.epoch = epoch; self.markedPoints = [] } }
        }
        camera.onPreview = { [weak self] image in Task { @MainActor in if let self, self.generation == current { self.preview = image } } }
        return camera
    }

    private func show(_ count: Int) {
        guard count != seenCount, Date().timeIntervalSince(lastSeenUpdate) > 0.3 else { return }
        lastSeenUpdate = Date(); seenCount = count
    }

    private func handle(_ event: LinkNode.Event) {
        switch event {
        case .ready: notice = nil
        case .problem(.localNetworkDenied): notice = Phrase("Yerel Ağ izni kapalı. Ayarlar > Duvar bölümünden aç.", "Local Network is not allowed. Turn it on in Settings > Duvar.")
        case .problem: notice = Phrase("Ağ hazır değil. Wi-Fi’ın açık olduğuna bak.", "The network is not ready. Check that Wi-Fi is on.")
        case .viewerConnected(let name): viewerName = name; notice = nil
        case .viewerDisconnected: viewerName = nil; mapProgress = nil
        case .wrongCode: notice = Phrase("Biri yanlış kod girdi.", "Somebody entered a wrong code.")
        case .lockedOut(let seconds):
            let n = Int(seconds.rounded())
            notice = Phrase("Çok fazla yanlış kod girildi. \(n) saniye bağlantı kapalı.", "Too many wrong codes. Connections are closed for \(n) seconds.")
        case .mapProgress(let value): mapProgress = value
        case .mapFailed: mapProgress = nil; notice = Phrase("Oda taraması bozuk geldi. Diğer telefondan yeniden gönder.", "The scan arrived damaged. Send it again from the other phone.")
        case .mapReceived(let id, let data): open(data, id: id)
        case .floorPointsRequested: viewerWantsPoints = true; markedPoints = []; dropMapIfAny()
        }
    }

    /// The two points are marked in this phone's own coordinates, not in the scan's.
    private func dropMapIfAny() { if receivedMap != nil { dropMap() } }

    private func open(_ data: Data, id: UUID) {
        let current = generation
        Task {
            let map = await Task.detached { () -> UncheckedMap? in
                (try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data)).map(UncheckedMap.init)
            }.value
            guard current == generation else { return }
            mapProgress = nil
            guard let map else { link?.reportMap(id: id, outcome: .unreadable); notice = Phrase("Oda taraması okunamadı.", "The scan could not be read."); return }
            link?.reportMap(id: id, outcome: .accepted)
            viewerWantsPoints = false
            receivedMap = (id, map.value)
            // Only a convenience for the next start; without it the viewer has to send the map again.
            disk.async { [maps] in try? maps.save(data, id: id) }
            camera.use(map: map.value, id: id)
        }
    }
    private struct UncheckedMap: @unchecked Sendable { let value: ARWorldMap }
}

extension FloorMark.Problem {
    var advice: Phrase {
        switch self {
        case .notReady: Phrase("Telefon yerini henüz bulamadı. Elinde yavaşça gezdir.", "The phone has not found its place yet. Move it slowly in your hand.")
        case .noFloor: Phrase("Zemin henüz tanınmadı. Kamerayı yere doğru yavaşça gezdir.", "The floor has not been found yet. Move the camera slowly over the floor.")
        case .notOnFloor: Phrase("Artı işareti yerde değil. Telefonu aşağı eğ ya da yaklaş.", "The cross is not on the floor. Tilt the phone down or go closer.")
        }
    }
}
#endif
