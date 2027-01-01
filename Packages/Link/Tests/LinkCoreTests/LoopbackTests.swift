import Testing
import Foundation
import Network
@testable import LinkCore

/// Collects events and waits for one.
final class Log<Event: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Event] = []
    var all: [Event] { lock.withLock { events } }
    func add(_ event: Event) { lock.withLock { events.append(event) } }
    func first<T>(within seconds: Double = 8, _ match: (Event) -> T?) async throws -> T {
        let end = Date() + seconds
        while Date() < end {
            if let found = all.lazy.compactMap(match).first { return found }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Timeout()
    }
    struct Timeout: Error {}
}

/// Real TLS over the loopback interface of this Mac. No Bonjour, nothing leaves the machine.
@Suite(.serialized) struct LoopbackTests {
    static let salt = PairingKey.newSalt()
    static let code = PairingCode()
    static let key = PairingKey.derive(code: code, salt: salt, iterations: 1000)
    static let otherKey = PairingKey.derive(code: PairingCode(), salt: salt, iterations: 1000)

    static func node(limiter: AttemptLimiter = AttemptLimiter()) async throws -> (LinkNode, Log<LinkNode.Event>, UInt16) {
        let log = Log<LinkNode.Event>()
        var configuration = LinkNode.Configuration(name: "Salon", deviceID: UUID(), key: key, salt: salt)
        configuration.loopbackOnly = true
        let node = LinkNode(configuration: configuration, limiter: limiter, onEvent: log.add)
        node.start()
        let port = try await log.first { if case .ready(let port) = $0 { port } else { nil } }
        return (node, log, port)
    }
    static func viewer(port: UInt16, key: Data = key, id: UUID = UUID(), version: UInt16 = LinkProtocol.version) -> (LinkViewer, Log<LinkViewer.Event>) {
        let log = Log<LinkViewer.Event>()
        let viewer = LinkViewer(endpoint: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!), key: key, deviceID: id, name: "Telefon",
                                loopbackOnly: true, version: version, onEvent: log.add)
        viewer.start()
        return (viewer, log)
    }
    static func phase(_ event: LinkViewer.Event) -> LinkViewer.Phase? { if case .phase(let phase) = event { phase } else { nil } }

    @Test func rightCodeConnectsAndMeasurementsArrive() async throws {
        let (node, nodeLog, port) = try await Self.node()
        let (viewer, log) = Self.viewer(port: port)
        defer { viewer.stop(); node.stop() }
        _ = try await log.first { Self.phase($0) == .connected(roomName: "Salon") ? true : nil }
        _ = try await nodeLog.first { if case .viewerConnected("Telefon") = $0 { true } else { nil } }
        node.send(NodeStatus(camera: .running, light: .dark, heat: .warm, position: .local, floor: .found, hasLiDAR: false, analysisRate: 9))
        _ = try await log.first { if case .status(let s) = $0, s.light == .dark { true } else { nil } }
        try await Task.sleep(for: .milliseconds(300)) // clock offset
        let sent = sampleFrame()
        node.send(sent)
        let got = try await log.first { if case .frame(let f) = $0 { f } else { nil } }
        #expect(got.subjects.map(\.tracked.outline) == sent.subjects.map(\.tracked.outline)); #expect(got.space == sent.space)
        #expect(abs(got.time - sent.time) < 0.05) // same machine, so the estimated offset must be about zero
        node.sendFloorPoints([SIMD3(1, 0, 2)], epoch: UUID())
        _ = try await log.first { if case .floorPoints(_, let p) = $0 { p } else { nil } }
        viewer.requestFloorPoints()
        _ = try await nodeLog.first { if case .floorPointsRequested = $0 { true } else { nil } }
    }

    @Test func wrongCodeNeverGetsInAndStops() async throws {
        let (node, nodeLog, port) = try await Self.node()
        let (viewer, log) = Self.viewer(port: port, key: Self.otherKey)
        defer { viewer.stop(); node.stop() }
        _ = try await log.first { Self.phase($0) == .wrongCode ? true : nil }
        _ = try await nodeLog.first { if case .wrongCode = $0 { true } else { nil } }
        try await Task.sleep(for: .seconds(1))
        #expect(log.all.compactMap(Self.phase).filter { $0 == .connecting }.count == 1) // no blind retries
        #expect(!nodeLog.all.contains { if case .viewerConnected = $0 { true } else { false } })
    }

    @Test func guessingLocksTheDoorEvenForTheRightCode() async throws {
        let (node, nodeLog, port) = try await Self.node(limiter: AttemptLimiter(maxFailures: 3, baseLockout: 2))
        defer { node.stop() }
        for _ in 0..<3 {
            let (viewer, log) = Self.viewer(port: port, key: Self.otherKey)
            _ = try await log.first { Self.phase($0) == .wrongCode ? true : nil }
            viewer.stop()
        }
        _ = try await nodeLog.first { if case .lockedOut = $0 { true } else { nil } }
        let (viewer, log) = Self.viewer(port: port)
        defer { viewer.stop() }
        _ = try await log.first { if case .retrying = Self.phase($0) { true } else { nil } }
        #expect(!log.all.contains { Self.phase($0) == .connected(roomName: "Salon") })
        // Gets in by itself once the lock is over.
        _ = try await log.first(within: 12) { Self.phase($0) == .connected(roomName: "Salon") ? true : nil }
    }

    @Test func plainTCPGetsNothing() async throws {
        let (node, nodeLog, port) = try await Self.node()
        defer { node.stop() }
        let connection = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: .tcp)
        let received = Log<Data>()
        connection.start(queue: .global())
        connection.send(content: try Codec.encode(.hello(Hello(role: .viewer, deviceID: UUID(), name: "x"))), completion: .idempotent)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in if let data { received.add(data) } }
        try await Task.sleep(for: .milliseconds(700))
        connection.cancel()
        #expect(!nodeLog.all.contains { if case .viewerConnected = $0 { true } else { false } })
        #expect(received.all.allSatisfy { !$0.starts(with: Codec.magic) }) // at most a TLS alert
    }

    @Test func mapTransferWithProgressAndLivePings() async throws {
        let (node, nodeLog, port) = try await Self.node()
        let (viewer, log) = Self.viewer(port: port)
        defer { viewer.stop(); node.stop() }
        _ = try await log.first { Self.phase($0) == .connected(roomName: "Salon") ? true : nil }
        var g = Seeded(50)
        let block = Data((0..<65_536).map { _ in UInt8.random(in: 0...255, using: &g) }), map = (0..<320).reduce(into: Data()) { d, _ in d.append(block) } // 20 MB
        let outgoing = try OutgoingMap(map), id = outgoing.id
        #expect(id == MapOffer.id(for: map))
        viewer.send(outgoing)
        let arrived = try await nodeLog.first(within: 30) { if case .mapReceived(id, let data) = $0 { data } else { nil } }
        #expect(arrived == map)
        node.reportMap(id: id, outcome: .accepted)
        _ = try await log.first { if case .mapResult(id, .accepted) = $0 { true } else { nil } }
        let progress = log.all.compactMap { event -> Double? in if case .mapProgress(id, let f) = event { f } else { nil } }
        #expect(progress.count > 10); #expect(progress == progress.sorted()); #expect(progress.last == 1)
    }

    @Test func noticesWhenTheRoomPhoneStopsAndKeepsTrying() async throws {
        let (first, _, port) = try await Self.node()
        let (viewer, log) = Self.viewer(port: port)
        defer { viewer.stop() }
        _ = try await log.first { Self.phase($0) == .connected(roomName: "Salon") ? true : nil }
        first.stop()
        _ = try await log.first { Self.phase($0) == .retrying(.goodbye(.stopped)) ? true : nil }
        try await Task.sleep(for: .seconds(2))
        #expect(log.all.compactMap(Self.phase).filter { $0 == .connecting }.count >= 2)
    }

    @Test func secondPhoneIsBusyButTheSamePhoneMayReturn() async throws {
        let (node, nodeLog, port) = try await Self.node()
        defer { node.stop() }
        let id = UUID()
        let (a, aLog) = Self.viewer(port: port, id: id)
        _ = try await aLog.first { Self.phase($0) == .connected(roomName: "Salon") ? true : nil }
        let (b, bLog) = Self.viewer(port: port)
        _ = try await bLog.first { Self.phase($0) == .retrying(.goodbye(.busy)) ? true : nil }
        b.stop()
        let (c, cLog) = Self.viewer(port: port, id: id)
        _ = try await cLog.first { Self.phase($0) == .connected(roomName: "Salon") ? true : nil }
        a.stop(); c.stop()
        _ = try await nodeLog.first { if case .viewerDisconnected = $0 { true } else { nil } }
    }

    @Test func otherVersionIsRefusedWithAReason() async throws {
        let (node, _, port) = try await Self.node()
        let (viewer, log) = Self.viewer(port: port, version: 99)
        defer { viewer.stop(); node.stop() }
        _ = try await log.first { Self.phase($0) == .refused(.versionMismatch) ? true : nil }
    }
}
