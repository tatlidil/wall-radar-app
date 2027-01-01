import Testing
import Foundation
import Network
import RadarKit
@testable import LinkCore

/// ios-10: a refusal must not cost the user a pairing that works.
@Suite(.serialized) struct PairingMemoryTests {
    struct Pairing: Equatable, Sendable { var key: Data; var name = "" }
    static let known = Pairing(key: LoopbackTests.key, name: "Salon")
    static func node(_ port: UInt16) -> DiscoveredNode {
        DiscoveredNode(id: UUID(), salt: LoopbackTests.salt, endpoint: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!))
    }

    /// Something on the network copies the announcement but does not know the code; the real room phone is there too.
    @Test func anImpostorDoesNotDeleteTheKey() async throws {
        var stranger = LinkNode.Configuration(name: "x", deviceID: UUID(), key: LoopbackTests.otherKey, salt: LoopbackTests.salt)
        stranger.loopbackOnly = true
        let strangerLog = Log<LinkNode.Event>(), impostor = LinkNode(configuration: stranger, onEvent: strangerLog.add)
        impostor.start()
        let badPort = try await strangerLog.first { if case .ready(let port) = $0 { port } else { nil } }
        let (real, _, port) = try await LoopbackTests.node()
        defer { impostor.stop(); real.stop() }

        var memory = PairingMemory(saved: Self.known)
        let found = [Self.node(badPort), Self.node(port)]
        let first = try #require(memory.target(among: found))
        let (viewer, log) = LoopbackTests.viewer(port: badPort, key: try #require(memory.current).key)
        _ = try await log.first { LoopbackTests.phase($0) == .wrongCode ? true : nil }
        viewer.stop()
        memory.refused(by: first.endpoint)

        #expect(memory.saved == Self.known && memory.current == Self.known && memory.refusal == .saved)
        // The other address with the same announcement is tried by itself, and lets us in.
        let second = try #require(memory.target(among: found))
        #expect(second.endpoint == found[1].endpoint)
        let (again, againLog) = LoopbackTests.viewer(port: port, key: try #require(memory.current).key)
        defer { again.stop() }
        _ = try await againLog.first { LoopbackTests.phase($0) == .connected(roomName: "Salon") ? true : nil }
        #expect(memory.accepted { $0.name = "Salon" } == Self.known && memory.refusal == nil)
    }

    @Test func aRefusedAddressIsTriedAgainOnlyWhenAsked() {
        var memory = PairingMemory(saved: Self.known)
        let only = [Self.node(5000)]
        memory.refused(by: only[0].endpoint)
        #expect(memory.target(among: only) == nil)
        memory.retry()
        #expect(memory.target(among: only) == only[0] && memory.refusal == nil)
    }

    @Test func aWrongNewCodeLeavesTheOldPairingAndARightOneReplacesIt() {
        var memory = PairingMemory(saved: Self.known)
        let typed = Pairing(key: LoopbackTests.otherKey)
        memory.propose(typed)
        #expect(memory.current == typed && memory.saved == Self.known)
        memory.refused(by: nil)
        #expect(memory.refusal == .newCode && memory.current == Self.known)
        // The question is about the new code; nothing connects behind the user's back.
        #expect(memory.target(among: [Self.node(5000)]) == nil)
        memory.propose(typed)
        #expect(memory.accepted { $0.name = "Mutfak" }?.name == "Mutfak")
        #expect(memory.saved == Pairing(key: LoopbackTests.otherKey, name: "Mutfak") && memory.candidate == nil)
        // First pairing ever, wrong code: nothing is remembered.
        var fresh = PairingMemory<Pairing>(saved: nil)
        fresh.propose(typed); fresh.refused(by: nil)
        #expect(fresh.current == nil && fresh.refusal == .newCode)
    }

    @Test func theScreenSaysWhichCodeWasRefused() {
        #expect(ViewerReading.state(phase: .wrongCode, status: nil, frameAge: nil) == .paused(Phrase("Kod tutmadı, yeniden gir", "Wrong code, enter it again")))
        #expect(ViewerReading.state(phase: .wrongCode, status: nil, frameAge: nil, refusedSaved: true) == .paused(Phrase("Oda telefonu bu kodu tanımadı", "The room phone did not accept this code")))
    }
}
