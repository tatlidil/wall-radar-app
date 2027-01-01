import Foundation
import Network

/// Which room phone the viewer belongs to. A pairing that worked once is given up only when the user removes it or a
/// newer code works: the id and salt of a room phone are announced in the clear, so a refusal may come from anybody.
public struct PairingMemory<Pairing: Equatable & Sendable>: Equatable, Sendable {
    public enum Refusal: Equatable, Sendable {
        /// A code just typed that was never accepted.
        case newCode
        /// The saved pairing. It is kept.
        case saved
    }
    /// Accepted by the room phone at least once.
    public private(set) var saved: Pairing?
    /// Typed, not accepted yet.
    public private(set) var candidate: Pairing?
    public private(set) var refusal: Refusal?
    /// Addresses that refused the saved pairing. Another one announcing the same room phone may be the real one.
    private var refusedBy: [NWEndpoint] = []

    public init(saved: Pairing?) { self.saved = saved }

    public var current: Pairing? { candidate ?? saved }

    public mutating func propose(_ pairing: Pairing) { candidate = pairing; refusal = nil; refusedBy = [] }

    /// The room phone let us in. `update` adds what is known only now, such as its name. Returns what must be stored.
    public mutating func accepted(_ update: (inout Pairing) -> Void) -> Pairing? {
        guard var pairing = current else { return nil }
        update(&pairing)
        self = PairingMemory(saved: pairing)
        return pairing
    }

    public mutating func refused(by endpoint: NWEndpoint?) {
        if candidate != nil { candidate = nil; refusal = .newCode; return }
        refusal = .saved
        if let endpoint, !refusedBy.contains(endpoint) { refusedBy.append(endpoint) }
    }

    /// The user wants to try the saved pairing again.
    public mutating func retry() { candidate = nil; refusal = nil; refusedBy = [] }

    /// Where to connect by itself, among the announcements that carry this pairing's id and salt. nil: wait for the user
    /// or for another announcement. No address is tried twice, which would only lock the room phone.
    public func target(among matching: [DiscoveredNode]) -> DiscoveredNode? {
        refusal == .newCode ? nil : matching.first { !refusedBy.contains($0.endpoint) }
    }
}

/// Notices that the paired room phone is gone while another one is waiting: a different old phone, or the app installed
/// again. Then the code field has to come back, without giving up the old pairing.
public struct OtherPhoneWatch: Sendable {
    /// Announcements do not all arrive at once.
    public static let patience: TimeInterval = 5
    private var since: TimeInterval?
    public init() {}

    /// - Parameter now: any clock that only goes forward.
    public mutating func isWaiting(paired: UUID?, announced: [UUID], isConnected: Bool, now: TimeInterval) -> Bool {
        guard let paired, !isConnected, !announced.isEmpty, !announced.contains(paired) else { since = nil; return false }
        let start = since ?? now
        since = start
        return now - start >= Self.patience
    }
}
