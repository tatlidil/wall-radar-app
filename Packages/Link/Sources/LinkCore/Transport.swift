import Foundation
import Network

public enum LinkCloseCause: Equatable, Sendable {
    /// We closed it.
    case local
    /// The other side does not know the code (or somebody is pretending to be it).
    case wrongKey
    case goodbye(GoodbyeReason)
    /// Nothing heard for too long.
    case silence
    case malformed
    case network(String)
    /// iOS refused local network access.
    case localNetworkDenied
}

enum LinkTLS {
    /// TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 (RFC 7905). The PSK proves both sides know the code, the ephemeral
    /// key exchange keeps recorded traffic unreadable even if the code leaks later. TLS 1.2 because
    /// Network.framework does not negotiate an external PSK with TLS 1.3 (checked on macOS 27).
    private static let cipherSuite: UInt16 = 0xCCAC
    private static let identity = Data("wallradar-room-phone".utf8)

    static func parameters(key: Data, loopbackOnly: Bool) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_add_pre_shared_key(options, dispatchData(key), dispatchData(identity))
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: cipherSuite)!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 8
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = !loopbackOnly
        if loopbackOnly { parameters.requiredInterfaceType = .loopback }
        return parameters
    }

    private static func dispatchData(_ data: Data) -> __DispatchData { data.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData }

    static func cause(of error: NWError) -> LinkCloseCause {
        switch error {
        case .tls(let status):
            // Bad record MAC (theirs, ours), decryption failed (theirs, ours), unknown PSK identity.
            [-9820, -9846, -9821, -9845, -9867].contains(status) ? .wrongKey : .network(error.debugDescription)
        // kDNSServiceErr_PolicyDenied: the user said no to the local network prompt.
        case .dns(let code) where code == -65570: .localNetworkDenied
        default: .network(error.debugDescription)
        }
    }
}

/// One TLS connection carrying framed messages. All calls and callbacks on `queue`.
final class LinkConnection {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let silenceLimit: TimeInterval
    private var parser = FrameParser()
    private var watchdog: DispatchSourceTimer?
    private var lastHeard = DispatchTime.now()
    private(set) var isReady = false
    private(set) var isClosed = false

    var onReady: () -> Void = {}
    var onMessage: (LinkMessage) -> Void = { _ in }
    /// Exactly once.
    var onClose: (LinkCloseCause) -> Void = { _ in }

    init(_ connection: NWConnection, queue: DispatchQueue, silenceLimit: TimeInterval = 5) {
        self.connection = connection; self.queue = queue; self.silenceLimit = silenceLimit
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                self.isReady = true
                self.lastHeard = .now()
                self.onReady()
                self.receive()
            // A failed handshake shows up as .waiting on the connecting side. We do our own retries.
            case .waiting(let error), .failed(let error): self.close(LinkTLS.cause(of: error))
            case .cancelled: self.close(.network("cancelled"))
            default: break
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Handshakes get longer: resolving a peer-to-peer service can take a few seconds.
            let limit = self.isReady ? self.silenceLimit : self.silenceLimit * 2
            if Double(DispatchTime.now().uptimeNanoseconds - self.lastHeard.uptimeNanoseconds) / 1e9 > limit { self.close(.silence) }
        }
        timer.resume()
        watchdog = timer
        connection.start(queue: queue)
    }

    func send(_ message: LinkMessage, completion: ((Bool) -> Void)? = nil) {
        guard isReady, !isClosed, let data = try? Codec.encode(message) else { completion?(false); return }
        connection.send(content: data, completion: .contentProcessed { error in completion?(error == nil) })
    }

    func close(_ cause: LinkCloseCause) {
        guard !isClosed else { return }
        isClosed = true
        watchdog?.cancel(); watchdog = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(cause)
        onReady = {}; onMessage = { _ in }; onClose = { _ in }
    }

    /// Says why, then closes.
    func close(sending reason: GoodbyeReason) {
        guard !isClosed, isReady else { close(.local); return }
        let connection = connection
        if let data = try? Codec.encode(.goodbye(reason)) {
            connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            // In case the other side is gone and the send never completes.
            queue.asyncAfter(deadline: .now() + 1) { connection.cancel() }
        }
        isClosed = true
        watchdog?.cancel(); watchdog = nil
        connection.stateUpdateHandler = nil
        onClose(.local)
        onReady = {}; onMessage = { _ in }; onClose = { _ in }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.lastHeard = .now()
                do {
                    for message in try self.parser.append(data) {
                        guard !self.isClosed else { return }
                        if case .goodbye(let reason) = message { self.close(.goodbye(reason)); return }
                        self.onMessage(message)
                    }
                } catch {
                    self.close(sending: .protocolError, reporting: .malformed)
                    return
                }
            }
            guard !self.isClosed else { return }
            if let error { self.close(LinkTLS.cause(of: error)) }
            else if isComplete { self.close(.network("closed")) }
            else { self.receive() }
        }
    }

    private func close(sending reason: GoodbyeReason, reporting cause: LinkCloseCause) {
        let report = onClose
        onClose = { _ in report(cause) }
        close(sending: reason)
    }
}
