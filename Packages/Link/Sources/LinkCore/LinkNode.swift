import Foundation
import Network

/// Room phone side of the link: advertises itself, lets one paired viewer in, sends measurements.
/// Only the message types in `LinkMessage` can leave this phone; there is no message that carries an image.
public final class LinkNode {
    public enum Event: Sendable {
        case ready(port: UInt16)
        case problem(LinkCloseCause)
        case viewerConnected(name: String)
        case viewerDisconnected
        case wrongCode
        case lockedOut(seconds: TimeInterval)
        case mapProgress(Double)
        case mapReceived(id: UUID, data: Data)
        case mapFailed
        case floorPointsRequested
    }

    public struct Configuration: Sendable {
        /// What the user called the room. Empty when not named: the viewer finds its own word for that.
        public var name: String
        public var deviceID: UUID
        public var key: Data
        public var salt: Data
        /// Tests only: no Bonjour, loopback interface.
        var loopbackOnly = false
        public init(name: String, deviceID: UUID, key: Data, salt: Data) { self.name = name; self.deviceID = deviceID; self.key = key; self.salt = salt }
    }

    private let configuration: Configuration
    private let queue = DispatchQueue(label: "wallradar.link.node")
    private let onEvent: (Event) -> Void
    private var listener: NWListener?
    private var isRunning = false
    private var handshakes: [ObjectIdentifier: LinkConnection] = [:]
    private var viewer: (connection: LinkConnection, deviceID: UUID)?
    private var limiter: AttemptLimiter
    private var status = NodeStatus()
    private var floorPoints: LinkMessage?
    private var frameInFlight = false
    private var map: MapReceiver?
    private static let maxHandshakes = 8

    /// `onEvent` is called on a private queue.
    public init(configuration: Configuration, limiter: AttemptLimiter = AttemptLimiter(), onEvent: @escaping (Event) -> Void) {
        self.configuration = configuration; self.limiter = limiter; self.onEvent = onEvent
    }

    deinit { listener?.cancel() }

    public func start() { queue.async { [self] in guard !isRunning else { return }; isRunning = true; listen() } }

    public func stop() {
        queue.async { [self] in
            isRunning = false
            listener?.cancel(); listener = nil
            handshakes.values.forEach { $0.close(.local) }; handshakes.removeAll()
            viewer?.connection.close(sending: .stopped); viewer = nil
            map = nil; floorPoints = nil
        }
    }

    /// Live data: if the previous frame is still waiting to leave, this one is dropped rather than queued.
    public func send(_ frame: SubjectFrame) {
        queue.async { [self] in
            guard let viewer, !frameInFlight else { return }
            frameInFlight = true
            viewer.connection.send(.frame(frame)) { [weak self] _ in self?.queue.async { self?.frameInFlight = false } }
        }
    }

    public func send(_ status: NodeStatus) {
        queue.async { [self] in self.status = status; viewer?.connection.send(.status(status)) }
    }

    /// An empty list tells the viewer that earlier points no longer hold.
    public func sendFloorPoints(_ points: [SIMD3<Float>], epoch: UUID) {
        queue.async { [self] in
            let message = LinkMessage.floorPoints(epoch: epoch, points: points)
            floorPoints = message; viewer?.connection.send(message)
        }
    }

    public func reportMap(id: UUID, outcome: MapOutcome) { queue.async { [self] in viewer?.connection.send(.mapResult(id: id, outcome: outcome)) } }

    private func listen() {
        do {
            let listener = try NWListener(using: LinkTLS.parameters(key: configuration.key, loopbackOnly: configuration.loopbackOnly))
            if !configuration.loopbackOnly {
                // Nothing personal and no language in the clear: the room's name is sent only after pairing.
                let record = LinkAdvertisement(deviceID: configuration.deviceID, salt: configuration.salt)
                listener.service = NWListener.Service(name: record.serviceName, type: LinkProtocol.serviceType, txtRecord: record.txt)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, listener === self.listener else { return }
                switch state {
                case .ready: self.onEvent(.ready(port: listener.port?.rawValue ?? 0))
                case .waiting(let error): self.onEvent(.problem(LinkTLS.cause(of: error)))
                case .failed(let error):
                    self.onEvent(.problem(LinkTLS.cause(of: error)))
                    listener.cancel(); self.listener = nil
                    self.relisten()
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            onEvent(.problem(.network(error.localizedDescription)))
            relisten()
        }
    }

    private func relisten() {
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in if let self, self.isRunning, self.listener == nil { self.listen() } }
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func accept(_ incoming: NWConnection) {
        guard isRunning, limiter.allows(at: now), handshakes.count < Self.maxHandshakes else { incoming.cancel(); return }
        let connection = LinkConnection(incoming, queue: queue)
        let id = ObjectIdentifier(connection)
        handshakes[id] = connection
        connection.onClose = { [weak self] cause in
            guard let self else { return }
            self.handshakes[id] = nil
            guard cause == .wrongKey, self.isRunning else { return }
            self.limiter.recordFailure(at: self.now)
            self.onEvent(.wrongCode)
            if !self.limiter.allows(at: self.now) {
                self.onEvent(.lockedOut(seconds: self.limiter.lockedUntil - self.now))
                // Guesses already in progress do not get to finish.
                let pending = self.handshakes.values
                self.handshakes.removeAll()
                pending.forEach { $0.close(.local) }
            }
        }
        connection.onReady = { [weak self] in self?.limiter.recordSuccess() }
        connection.onMessage = { [weak self, weak connection] message in
            guard let self, let connection else { return }
            guard case .hello(let hello) = message, hello.role == .viewer else { connection.close(sending: .protocolError); return }
            guard hello.version == LinkProtocol.version else { connection.close(sending: .versionMismatch); return }
            self.admit(connection, hello: hello)
        }
        connection.start()
    }

    private func admit(_ connection: LinkConnection, hello: Hello) {
        if let current = viewer {
            guard current.deviceID == hello.deviceID else { connection.close(sending: .busy); return }
            // The same phone came back before we noticed it had gone.
            current.connection.onClose = { _ in }
            current.connection.close(sending: .replaced)
        }
        handshakes[ObjectIdentifier(connection)] = nil
        viewer = (connection, hello.deviceID)
        frameInFlight = false; map = nil
        connection.onClose = { [weak self, weak connection] _ in
            guard let self, self.viewer?.connection === connection else { return }
            self.viewer = nil; self.map = nil
            if self.isRunning { self.onEvent(.viewerDisconnected) }
        }
        connection.onMessage = { [weak self] in self?.handle($0) }
        connection.send(.hello(Hello(role: .node, deviceID: configuration.deviceID, name: configuration.name)))
        connection.send(.status(status))
        if let floorPoints { connection.send(floorPoints) }
        onEvent(.viewerConnected(name: hello.name))
    }

    private func handle(_ message: LinkMessage) {
        guard let connection = viewer?.connection else { return }
        switch message {
        case .ping(let sequence, let sent):
            let now = Date().timeIntervalSinceReferenceDate
            connection.send(.pong(sequence: sequence, pingSent: sent, received: now, sent: now))
        case .requestFloorPoints: onEvent(.floorPointsRequested)
        case .mapOffer(let offer):
            do { map = try MapReceiver(offer: offer); onEvent(.mapProgress(0)) }
            catch { connection.send(.mapResult(id: offer.id, outcome: .tooLarge)) }
        case .mapChunk(let id, let index, let data):
            guard map != nil else { return }
            do {
                let complete = try map!.add(id: id, index: index, chunk: data)
                let received = map!.data.count, total = Int(map!.offer.byteCount)
                if index % 8 == 0 || complete != nil {
                    connection.send(.mapProgress(id: id, receivedBytes: UInt32(received)))
                    onEvent(.mapProgress(Double(received) / Double(total)))
                }
                if let complete { map = nil; onEvent(.mapReceived(id: id, data: complete)) }
            } catch {
                map = nil
                connection.send(.mapResult(id: id, outcome: .corrupted))
                onEvent(.mapFailed)
            }
        // A viewer has no business sending these.
        case .hello, .goodbye, .pong, .frame, .status, .mapProgress, .mapResult, .floorPoints: connection.close(sending: .protocolError)
        }
    }
}

/// What the room phone announces on the local network.
struct LinkAdvertisement: Equatable {
    var deviceID: UUID
    var salt: Data

    var serviceName: String { "Duvar " + deviceID.uuidString.prefix(4) }
    var txt: NWTXTRecord { NWTXTRecord(["v": "\(LinkProtocol.version)", "id": deviceID.uuidString, "salt": salt.base64EncodedString()]) }

    init(deviceID: UUID, salt: Data) { self.deviceID = deviceID; self.salt = salt }

    /// A room phone whose app is older or newer than ours.
    static func isOtherVersion(_ txt: NWTXTRecord) -> Bool { txt["v"].flatMap(UInt16.init).map { $0 != LinkProtocol.version } ?? false }

    /// nil for anything that is not a well-formed announcement of a version we speak.
    init?(txt: NWTXTRecord) {
        guard txt["v"] == "\(LinkProtocol.version)", let id = txt["id"].flatMap(UUID.init(uuidString:)),
              let salt = txt["salt"].flatMap({ Data(base64Encoded: $0) }), salt.count == PairingKey.saltLength else { return nil }
        deviceID = id; self.salt = salt
    }
}
