import Foundation
import KovletFFI
import Security

/// Generic-password Keychain items, `…AfterFirstUnlockThisDeviceOnly`:
/// readable by background sync after the first unlock, never restored to another device.
struct KeychainItems: Sendable {
    let service: String

    private func base(_ account: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        #if os(macOS)
        // The iOS-style (data protection) keychain; see `run` for the fallback.
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    /// Runs a Keychain call. On macOS, a process without a signed application
    /// identifier (e.g. `swift test`) can't use the data protection keychain:
    /// fall back to the file-based login keychain there.
    private func run(_ query: [String: Any], _ call: ([String: Any]) -> OSStatus) -> OSStatus {
        let status = call(query)
        #if os(macOS)
        if status == errSecMissingEntitlement {
            var q = query
            q.removeValue(forKey: kSecUseDataProtectionKeychain as String)
            return call(q)
        }
        #endif
        return status
    }

    func read(_ account: String) throws -> Data? {
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = run(q) { SecItemCopyMatching($0 as CFDictionary, &out) }
        switch status {
        case errSecSuccess:
            return out as? Data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainItems.error("read", status)
        }
    }

    func write(_ account: String, _ data: Data) throws {
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = run(base(account)) { SecItemUpdate($0 as CFDictionary, attrs as CFDictionary) }
        if status == errSecItemNotFound {
            let add = base(account).merging(attrs) { _, new in new }
            status = run(add) { SecItemAdd($0 as CFDictionary, nil) }
        }
        guard status == errSecSuccess else { throw KeychainItems.error("write", status) }
    }

    func delete(_ account: String) throws {
        let status = run(base(account)) { SecItemDelete($0 as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainItems.error("delete", status) }
    }

    static func error(_ op: String, _ status: OSStatus) -> KovletClientError {
        let text = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        return KovletClientError(code: "storage", message: "Keychain \(op) failed: \(text)", details: ["os_status": .number(Double(status))])
    }

    /// `<bundle id>.kovlet`, or `kovlet.<app name>` outside an app bundle, for
    /// the default API URL; any other `baseURL` appends `@<host:port>`, so
    /// sign-ins to different servers stay apart.
    static func defaultService(appName: String, baseURL: URL?) -> String {
        defaultService(appName: appName, baseURL: baseURL, bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    static func defaultService(appName: String, baseURL: URL?, bundleIdentifier: String?) -> String {
        let base: String
        if let id = bundleIdentifier, !id.isEmpty {
            base = id + ".kovlet"
        } else {
            base = "kovlet." + appName
        }
        return base + ServerKey.suffix(baseURL?.absoluteString)
    }
}

/// Keeps the core's secrets (session and refresh tokens, the client ID) in the
/// Keychain as generic passwords: service `<bundle id>.kovlet` (plus
/// `@<host:port>` for a server other than the default API URL), account = the
/// core's key, accessible after first unlock, this device only.
public final class KeychainSecretStore: ForeignSecretStore, @unchecked Sendable {
    private let items: KeychainItems

    /// - Parameter service: the Keychain service; default `<bundle id>.kovlet`.
    public init(service: String) {
        items = KeychainItems(service: service)
    }

    public func get(key: String) -> String? {
        guard let data = try? items.read(key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func set(key: String, value: String) throws {
        do {
            try items.write(key, Data(value.utf8))
        } catch {
            throw KovletClientError.wrap(error, code: "storage").ffi
        }
    }

    public func delete(key: String) throws {
        do {
            try items.delete(key)
        } catch {
            throw KovletClientError.wrap(error, code: "storage").ffi
        }
    }
}
