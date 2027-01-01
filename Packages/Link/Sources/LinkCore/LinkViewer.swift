import Foundation
import Network
import RadarKit

public struct DiscoveredNode: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var salt: Data
    public var endpoint: NWEndpoint
    /// "Oda telefonu 1A2B". The room phone shows the same four characters.
    public var name: String { L("Oda telefonu", "Room phone") + " " + Self.tag(id) }
    public static func tag(_ id: UUID) -> String { String(id.uuidString.prefix(4)) }
}

/// Finds room phones on the local network and over peer-to-peer Wi-Fi.
public final class LinkBrowser {
    private let queue = DispatchQueue(label: "wallradar.link.browser")
    private var browser: NWBrowser?
    private var generation = 0
    private let onNodes: ([DiscoveredNode], Bool) -> Void
    private let onProblem: (LinkCloseCause?) -> Void

    /// Callbacks come on a private queue. `onNodes` also tells whether a room phone with another app version is there, which
    /// cannot be connected to. `onProblem(nil)` means browsing works.
    public init(onNodes: @escaping (_ nodes: [DiscoveredNode], _ otherVersion: Bool) -> Void, onProblem: @escaping (LinkCloseCause?) -> Void) {
        self.onNodes = onNodes; self.onProblem = onProblem
    }

    deinit { browser?.cancel() }

    public func start() { queue.async { [self] in guard browser == nil else { return }; generation += 1; browse() } }
    public func stop() { queue.async { [self] in generation += 1; browser?.cancel(); browser = nil } }

    private func browse() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: LinkProtocol.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var nodes: [DiscoveredNode] = [], otherVersion = false
            for result in results {
                guard case .bonjour(let txt) = result.metadata else { continue }
                if let record = LinkAdvertisement(txt: txt) { nodes.append(DiscoveredNode(id: record.deviceID, salt: record.salt, endpoint: result.endpoint)) }
                else if LinkAdvertisement.isOtherVersion(txt) { otherVersion = true }
            }
            self?.onNodes(nodes.sorted { $0.id.uuidString < $1.id.uuidString }, otherVersion)
        }
        let current = generation
        browser.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == current else { return }
            switch state {
            case .ready: self.onProblem(nil)
            case .waiting(let error): self.onProblem(LinkTLS.cause(of: error))
            case .failed(let error):
                self.onProblem(LinkTLS.cause(of: error))
                self.browser?.cancel(); self.browser = nil
                self.queue.asyncAfter(deadline: .now() + 2) { if self.generation == current, self.browser == nil { self.browse() } }
            default: break
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }
}

/// Viewer side of the link: connects, stays connected, measures the clock offset, sends the world map.
public final class LinkViewer {
    public enum Phase: Equatable, Sendable {
        case connecting
        case connected(roomName: String)
        /// Lost or not reachable; trying again by itself.
        case retrying(LinkCloseCause)
        /// Stopped for good; needs the user.
        case wrongCode
        case refused(GoodbyeReason)
    }

    public enum Event: Sendable {
        case phase(Phase)
        /// Times inside are already on this phone's clock.
        case frame(SubjectFrame)
        case status(NodeStatus)
        case mapProgress(id: UUID, fraction: Double)
        case mapResult(id: UUID, outcome: MapOutcome)
        case floorPoints(epoch: UUID, points: [SIMD3<Float>])
    }

    private let endpoint: NWEndpoint
    private let key: Data
    private let hello: Hello
    private let loopbackOnly: Bool
    private let onEvent: (Event) -> Void
    private let queue = DispatchQueue(label: "wallradar.link.viewer")
    private var connection: LinkConnection?
    private var isRunning = false
    private var isAdmitted = false
    private var failures = 0
    private var pingTimer: DispatchSourceTimer?
    private var pingSequence: UInt32 = 0
    private var pendingPing: (sequence: UInt32, sent: TimeInterval)?
    private var clock = ClockSync()
    private var lastSequence: UInt32?
    private var map: MapSender?

    /// `onEvent` is called on a private queue.
    public convenience init(endpoint: NWEndpoint, key: Data, deviceID: UUID, name: String, onEvent: @escaping (Event) -> Void) {
        self.init(endpoint: endpoint, key: key, deviceID: deviceID, name: name, loopbackOnly: false, onEvent: onEvent)
    }

    init(endpoint: NWEndpoint, key: Data, deviceID: UUID, name: String, loopbackOnly: Bool, version: UInt16 = LinkProtocol.version,
         onEvent: @escaping (Event) -> Void) {
        self.endpoint = endpoint; self.key = key; self.loopbackOnly = loopbackOnly; self.onEvent = onEvent
        hello = Hello(version: version, role: .viewer, deviceID: deviceID, name: name)
    }

    public func start() { queue.async { [self] in guard !isRunning else { return }; isRunning = true; failures = 0; connect() } }

    public func stop() {
        queue.async { [self] in
            isRunning = false
            pingTimer?.cancel(); pingTimer = nil
            connection?.close(sending: .stopped); connection = nil
            map = nil
        }
    }

    public func send(_ map: OutgoingMap) {
        let sender = map.sender
        queue.async { [self] in
            guard isAdmitted, let connection else { onEvent(.mapResult(id: sender.offer.id, outcome: .corrupted)); return }
            self.map = sender
            connection.send(.mapOffer(sender.offer))
            sendNextChunk(of: sender.offer.id)
        }
    }

    public func requestFloorPoints() { queue.async { [self] in if isAdmitted { connection?.send(.requestFloorPoints) } } }

    private func connect() {
        guard isRunning else { return }
        onEvent(.phase(.connecting))
        let connection = LinkConnection(NWConnection(to: endpoint, using: LinkTLS.parameters(key: key, loopbackOnly: loopbackOnly)), queue: queue)
        isAdmitted = false; lastSequence = nil; pendingPing = nil
        connection.onReady = { [weak self, weak connection] in if let self { connection?.send(.hello(self.hello)) } }
        connection.onMessage = { [weak self] in self?.handle($0) }
        connection.onClose = { [weak self] in self?.closed($0) }
        self.connection = connection
        connection.start()
    }

    private func closed(_ cause: LinkCloseCause) {
        connection = nil; isAdmitted = false
        pingTimer?.cancel(); pingTimer = nil
        if let map { onEvent(.mapResult(id: map.offer.id, outcome: .corrupted)); self.map = nil }
        guard isRunning else { return }
        switch cause {
        // Trying a wrong code again would only lock the room phone.
        case .wrongKey: isRunning = false; onEvent(.phase(.wrongCode))
        case .goodbye(.versionMismatch): isRunning = false; onEvent(.phase(.refused(.versionMismatch)))
        default:
            onEvent(.phase(.retrying(cause)))
            let delay = min(0.5 * pow(2, Double(failures)), 8)
            failures = min(failures + 1, 8)
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isRunning, self.connection == nil else { return }
                self.connect()
            }
        }
    }

    private func handle(_ message: LinkMessage) {
        guard let connection else { return }
        if !isAdmitted {
            guard case .hello(let peer) = message, peer.role == .node else { connection.close(.malformed); return }
            guard peer.version == LinkProtocol.version else { connection.close(.goodbye(.versionMismatch)); return }
            isAdmitted = true; failures = 0; clock = ClockSync()
            startPinging()
            onEvent(.phase(.connected(roomName: peer.name)))
            return
        }
        switch message {
        case .pong(let sequence, let sent, let received, let replied):
            guard let pending = pendingPing, pending.sequence == sequence, pending.sent == sent else { return }
            pendingPing = nil
            clock.add(t0: sent, t1: received, t2: replied, t3: Date().timeIntervalSinceReferenceDate)
        case .frame(var frame):
            // Without a clock offset we could not say how old a frame is, so it is not shown.
            guard clock.offset != nil, lastSequence.map({ frame.sequence > $0 }) ?? true else { return }
            lastSequence = frame.sequence
            frame.time = clock.toLocal(frame.time) ?? frame.time
            for index in frame.subjects.indices {
                frame.subjects[index].tracked.time = clock.toLocal(frame.subjects[index].tracked.time) ?? frame.time
            }
            onEvent(.frame(frame))
        case .status(let status): onEvent(.status(status))
        case .mapProgress(let id, let bytes):
            guard let map, map.offer.id == id else { return }
            onEvent(.mapProgress(id: id, fraction: min(Double(bytes) / Double(map.offer.byteCount), 1)))
        case .mapResult(let id, let outcome):
            if map?.offer.id == id { map = nil }
            onEvent(.mapResult(id: id, outcome: outcome))
        case .floorPoints(let epoch, let points): onEvent(.floorPoints(epoch: epoch, points: points))
        case .hello, .goodbye, .ping, .mapOffer, .mapChunk, .requestFloorPoints: connection.close(sending: .protocolError)
        }
    }

    private func startPinging() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // A few quick round trips first, so frames can be dated right after connecting.
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in self?.ping() }
        timer.resume()
        pingTimer = timer
        for delay in [0.1, 0.2, 0.3] { queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.ping() } }
    }

    private func ping() {
        guard isAdmitted, let connection else { return }
        pingSequence &+= 1
        let sent = Date().timeIntervalSinceReferenceDate
        pendingPing = (pingSequence, sent)
        connection.send(.ping(sequence: pingSequence, sent: sent))
    }

    /// One chunk at a time: the next leaves when the last was handed to the network, so pings still get through.
    private func sendNextChunk(of id: UUID) {
        guard map?.offer.id == id, let chunk = map?.next() else { return }
        connection?.send(chunk) { [weak self] sent in
            guard sent else { return }
            self?.queue.async { self?.sendNextChunk(of: id) }
        }
    }
}
