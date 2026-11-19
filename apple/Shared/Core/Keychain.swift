import Foundation
import Security

/// Generic-password Keychain storage for the pairing key (phone and watch each keep their own).
enum Keychain {
    static let service = "dev.wisp.pairing"

    @discardableResult
    static func set(_ value: String?, account: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        // Readable after the first unlock so background relaunches (wait requests finishing
        // while the phone is locked, WatchConnectivity wake-ups) can still authenticate.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func get(account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Where the Mac is and how to authenticate. Address in UserDefaults, key in the Keychain.
final class PairingStore {
    static let shared = PairingStore()
    private let defaults: UserDefaults
    private let addressKey = "wisp.macAddress"
    private let keyAccount = "pairingKey"
    /// In-memory key for demo / test sessions so they never touch the real Keychain item.
    var overrideKey: String?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var address: String {
        get { defaults.string(forKey: addressKey) ?? "" }
        set { defaults.set(newValue, forKey: addressKey) }
    }

    /// Set when the Keychain refused the key (an unsigned simulator build has no keychain
    /// entitlement). The key is then kept in memory only, for this launch.
    private(set) var keychainFailed = false
    private var memoryKey: String?

    var key: String {
        get { overrideKey ?? Keychain.get(account: keyAccount) ?? memoryKey ?? "" }
        set {
            if overrideKey != nil { overrideKey = newValue; return }
            keychainFailed = !Keychain.set(newValue, account: keyAccount)
            memoryKey = keychainFailed ? newValue : nil
        }
    }

    var config: PairingConfig? {
        guard let url = PairingConfig.normalize(address), !key.isEmpty else { return nil }
        return PairingConfig(baseURL: url, pairingKey: key)
    }
}
