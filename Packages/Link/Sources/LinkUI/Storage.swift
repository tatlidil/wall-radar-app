#if os(iOS)
import Foundation
import Security
import LinkCore

/// Keychain items that never leave this phone (no iCloud, no backup to another device).
enum Vault {
    private static func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.example.wallradar.link", kSecAttrAccount: account]
    }
    static func load<T: Decodable>(_: T.Type, _ account: String) -> T? {
        var query = query(account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    @discardableResult static func save<T: Encodable>(_ value: T, _ account: String) -> Bool {
        guard let data = try? JSONEncoder().encode(value) else { return false }
        delete(account)
        var query = query(account)
        query[kSecValueData] = data
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }
    static func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }
}

enum DeviceIdentity {
    /// Random, made on first use; says nothing about the phone or its owner. Lives in the Keychain next to the pairing,
    /// which stays when the app is deleted and installed again, so the other phone still recognises this one.
    static let id: UUID = {
        let key = "link.deviceID", defaults = UserDefaults.standard
        if let id = Vault.load(UUID.self, "device") { return id }
        // Up to 0.1 it was only in the settings; they stay as a second copy for a Keychain that does not answer.
        let id = defaults.string(forKey: key).flatMap(UUID.init) ?? UUID()
        Vault.save(id, "device")
        defaults.set(id.uuidString, forKey: key)
        return id
    }()
}

/// The room phone's own code. Kept until the user asks for a new one, so the viewer reconnects by itself.
struct NodePairing: Codable, Sendable {
    var symbols: String
    var salt: Data
    var code: PairingCode { (try? PairingCode(parsing: symbols)) ?? PairingCode() }

    static func loadOrCreate() -> NodePairing {
        if let saved = Vault.load(NodePairing.self, "node"), saved.salt.count == PairingKey.saltLength, (try? PairingCode(parsing: saved.symbols)) != nil { return saved }
        let fresh = NodePairing(symbols: PairingCode().symbols, salt: PairingKey.newSalt())
        Vault.save(fresh, "node")
        return fresh
    }
    static func forget() { Vault.delete("node") }
}

/// What the viewer remembers: the derived key, not the code.
struct ViewerPairing: Codable, Sendable, Equatable {
    var nodeID: UUID
    var salt: Data
    var key: Data
    var roomName: String

    static func load() -> ViewerPairing? { Vault.load(ViewerPairing.self, "viewer") }
    func save() { Vault.save(self, "viewer") }
    static func forget() { Vault.delete("viewer") }
}

/// Two marked points, kept so that restarting this app does not void them.
extension ManualAgreement {
    private static let key = "link.agreement"
    static func load() -> ManualAgreement? { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }
    static func forget() { UserDefaults.standard.removeObject(forKey: key) }
}
#endif
