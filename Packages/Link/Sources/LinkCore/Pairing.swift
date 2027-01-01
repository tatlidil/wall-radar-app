import Foundation
import CommonCrypto

/// The code shown on the room phone and typed on the viewer.
/// 11 random base-32 symbols (55 bits) plus one check symbol, shown as XXXX-XXXX-XXXX.
public struct PairingCode: Equatable, Sendable {
    /// Crockford base 32: no I, L, O or U, so it can be read across a room and typed on any keyboard.
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    public static let length = 12
    static let randomSymbols = 11

    /// 12 canonical symbols without separators.
    public let symbols: String

    public enum ParseError: Error, Equatable { case wrongLength(Int), badCharacter(Character), typo }

    public init() {
        var generator = SystemRandomNumberGenerator()
        self.init(using: &generator)
    }

    init<G: RandomNumberGenerator>(using generator: inout G) {
        let values = (0..<Self.randomSymbols).map { _ in Int.random(in: 0..<32, using: &generator) }
        symbols = String((values + [Self.check(values)]).map { Self.alphabet[$0] })
    }

    /// Accepts lower case, spaces, dashes, the usual look-alikes and Turkish I/ı/İ. A typo is caught here,
    /// before it costs an attempt on the room phone.
    public init(parsing text: String) throws {
        var values: [Int] = []
        for character in text where !character.isWhitespace && character != "-" && character != "–" && character != "—" {
            let canonical: Character
            switch character {
            case "o", "O", "ö", "Ö": canonical = "0"
            case "i", "I", "ı", "İ", "l", "L": canonical = "1"
            default: canonical = Character(String(character).uppercased(with: Locale(identifier: "en_US_POSIX")).prefix(1).description)
            }
            guard let value = Self.alphabet.firstIndex(of: canonical) else { throw ParseError.badCharacter(character) }
            values.append(value)
        }
        guard values.count == Self.length else { throw ParseError.wrongLength(values.count) }
        guard Self.check(Array(values.dropLast())) == values.last else { throw ParseError.typo }
        symbols = String(values.map { Self.alphabet[$0] })
    }

    public var display: String {
        stride(from: 0, to: symbols.count, by: 4).map { offset in
            let start = symbols.index(symbols.startIndex, offsetBy: offset)
            return String(symbols[start..<symbols.index(start, offsetBy: 4)])
        }.joined(separator: "-")
    }

    /// Weighted sum modulo the prime 31: catches any single wrong symbol and any swap of neighbouring random
    /// symbols, except when the pair is 0 and Z.
    private static func check(_ values: [Int]) -> Int {
        values.enumerated().reduce(0) { ($0 + ($1.offset + 2) * $1.element) % 31 }
    }
}

public enum PairingKey {
    public static let saltLength = 16
    /// OWASP Password Storage Cheat Sheet value for PBKDF2-HMAC-SHA256. Adds about 19 bits of work to the
    /// 55 random bits, for someone who impersonates the room phone and then guesses offline.
    public static let iterations: UInt32 = 600_000

    public static func newSalt() -> Data { Data((0..<saltLength).map { _ in UInt8.random(in: .min ... .max) }) }

    /// Slow on purpose (tenths of a second on a phone). Call off the main thread.
    public static func derive(code: PairingCode, salt: Data, iterations: UInt32 = iterations) -> Data {
        // Domain separation, so the same code can never yield the key of another version of the protocol.
        let fullSalt = Data("wallradar-link-v\(LinkProtocol.version)".utf8) + salt
        let password = Array(code.symbols.utf8).map { Int8(bitPattern: $0) }
        var key = [UInt8](repeating: 0, count: 32)
        let status = fullSalt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.count,
                                 saltBytes.bindMemory(to: UInt8.self).baseAddress, fullSalt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &key, key.count)
        }
        precondition(status == kCCSuccess, "PBKDF2 parameters are constants and cannot be invalid")
        return Data(key)
    }
}

/// Slows down guessing. Global rather than per address: on a local network an address costs nothing to change.
public struct AttemptLimiter: Sendable {
    public let maxFailures: Int
    public let window: TimeInterval
    public let baseLockout: TimeInterval
    public let maxLockout: TimeInterval
    private var failures: [TimeInterval] = []
    private var consecutiveLockouts = 0
    public private(set) var lockedUntil: TimeInterval = -.infinity

    /// Network.framework tries every address of a phone (IPv4, IPv6, peer-to-peer), so one wrong code can count as four
    /// or five failures. Twelve a minute is still hopeless against 55 random bits.
    public init(maxFailures: Int = 12, window: TimeInterval = 60, baseLockout: TimeInterval = 30, maxLockout: TimeInterval = 900) {
        self.maxFailures = maxFailures; self.window = window; self.baseLockout = baseLockout; self.maxLockout = maxLockout
    }

    public func allows(at now: TimeInterval) -> Bool { now >= lockedUntil }

    public mutating func recordFailure(at now: TimeInterval) {
        failures.removeAll { now - $0 > window }
        failures.append(now)
        guard failures.count >= maxFailures else { return }
        failures.removeAll()
        lockedUntil = now + min(baseLockout * pow(2, Double(consecutiveLockouts)), maxLockout)
        consecutiveLockouts = min(consecutiveLockouts + 1, 16)
    }

    public mutating func recordSuccess() { failures.removeAll(); consecutiveLockouts = 0 }
}
