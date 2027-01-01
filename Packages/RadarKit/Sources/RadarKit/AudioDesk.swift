import Foundation
#if os(iOS)
import AVFAudio
#endif

/// The phone has one audio session. Only this sets its category and switches it on or off, so that no part of the app can
/// take it from another or leave the user's music silent. Usable from any queue; `take` can block for a moment, so not on main.
public final class AudioDesk: @unchecked Sendable {
    /// Later ones win over earlier ones: the siren over sonar over the wall sensor.
    public enum Owner: Int, Sendable, CaseIterable, Comparable {
        case contact, sonar, siren
        public static func < (a: Owner, b: Owner) -> Bool { a.rawValue < b.rawValue }
    }
    /// Somebody more important has the session. Try again later; do not open the microphone.
    public struct Busy: Error, Equatable { public let owner: Owner }

    protocol Session: AnyObject {
        /// Sets everything `owner` needs and activates.
        func set(for owner: Owner) throws
        /// Gives the sound back to other apps.
        func close()
    }

    private let session: any Session
    // Recursive: the session posts some of its notifications before a call returns.
    private let lock = NSRecursiveLock()
    private var owners: Set<Owner> = []

    init(session: any Session) { self.session = session }

    public var current: Owner? { lock.withLock { owners.max() } }

    /// Sets the session for `owner` and activates it. Call it again to renew, e.g. after an interruption.
    /// Throws `Busy`, or the error of the session; then `owner` holds nothing it did not hold before.
    public func take(_ owner: Owner) throws {
        try lock.withLock {
            if let top = owners.max(), top > owner { throw Busy(owner: top) }
            do { try session.set(for: owner) } catch {
                // It may have been activated before it failed, and nobody would ever switch it off again.
                if owners.isEmpty { session.close() }
                else if !owners.contains(owner), let rest = owners.max() { try? session.set(for: rest) }
                throw error
            }
            owners.insert(owner)
        }
    }

    /// Call when the own engine or player has stopped. Whoever still holds the session gets its settings back; after the last
    /// one it is deactivated and other apps are told to go on. Harmless when `owner` holds nothing.
    public func leave(_ owner: Owner) {
        lock.withLock {
            let wasTop = owners.max() == owner
            guard owners.remove(owner) != nil else { return }
            if owners.isEmpty { session.close() }
            else if wasTop, let rest = owners.max() { try? session.set(for: rest) }
        }
    }
}

#if os(iOS)
public extension AudioDesk {
    static let shared = AudioDesk(session: PhoneSession())

    /// For the siren: true when the sound comes out of the phone itself. Tries to bring it back when it does not.
    func forceSpeaker() -> Bool {
        let session = AVAudioSession.sharedInstance()
        func isOn() -> Bool { session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker } }
        if isOn() { return true }
        try? session.overrideOutputAudioPort(.speaker)
        return isOn()
    }
}

private final class PhoneSession: AudioDesk.Session {
    private let session = AVAudioSession.sharedInstance()

    func set(for owner: AudioDesk.Owner) throws {
        switch owner {
        case .contact:
            // Measurement mode: least system processing, which would otherwise pump the level and cut the low end.
            // Music stays where it was, on AirPods too; only the microphone is ours.
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .allowBluetoothA2DP, .defaultToSpeaker])
            // A ringing banner call must not cut the microphone.
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            try session.setActive(true)
            // The back faces the wall. Phones without a separate back microphone keep their default.
            _ = try? choose(.back)
        case .sonar:
            // Measurement mode: no echo cancelling, no automatic gain. No Bluetooth option, so it is never chosen.
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .mixWithOthers])
            try? session.setPrefersNoInterruptionsFromSystemAlerts(false)
            try? session.setPreferredSampleRate(48_000)
            try? session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            // The bottom microphone sits next to the main speaker, which gives the cleanest direct path.
            if let bottom = try choose(.bottom), bottom.supportedPolarPatterns?.contains(.omnidirectional) == true {
                try? bottom.setPreferredPolarPattern(.omnidirectional)
            }
            if session.currentRoute.outputs.contains(where: { $0.portType == .builtInReceiver }) { try session.overrideOutputAudioPort(.speaker) }
        case .siren:
            // Not `.playback`: that would send the siren to a connected Bluetooth speaker. Not mixed: nothing plays over it.
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            try session.setActive(true)
            // Also with a cable plugged in.
            try? session.overrideOutputAudioPort(.speaker)
        }
    }

    func close() {
        try? session.setPrefersNoInterruptionsFromSystemAlerts(false)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    @discardableResult
    private func choose(_ side: AVAudioSession.Orientation) throws -> AVAudioSessionDataSourceDescription? {
        guard let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) else { return nil }
        try session.setPreferredInput(mic)
        guard let source = mic.dataSources?.first(where: { $0.orientation == side }) else { return nil }
        try? mic.setPreferredDataSource(source)
        return source
    }
}
#endif
