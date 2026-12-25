import CryptoKit
import Foundation
import KovletFFI
import Security

/// The device key: a P-256 signing key that never
/// leaves this device.
///
/// - With a Secure Enclave (iPhone, iPad, Apple silicon and T2 Macs), the key
///   lives in it; the Keychain holds only its encrypted `dataRepresentation`,
///   which is useless on any other device.
/// - Without one (the iOS Simulator, older Macs), a software P-256 key in the
///   Keychain, `…ThisDeviceOnly`.
///
/// Signatures are raw `r‖s` (64 bytes), which the server accepts.
public final class SecureEnclaveKey: ForeignDeviceKey, @unchecked Sendable {
    private enum Material {
        case enclave(SecureEnclave.P256.Signing.PrivateKey)
        case software(P256.Signing.PrivateKey)

        var publicKey: P256.Signing.PublicKey {
            switch self {
            case .enclave(let k): return k.publicKey
            case .software(let k): return k.publicKey
            }
        }
    }

    // The stored blob starts with one tag byte.
    private static let enclaveTag: UInt8 = 1
    private static let softwareTag: UInt8 = 2

    private let items: KeychainItems
    private let account: String
    private let useSecureEnclave: Bool
    private let lock = NSLock()
    private var material: Material

    /// Loads the key from the Keychain, or creates and stores a new one.
    ///
    /// - Parameters:
    ///   - service: the Keychain service; `KovletClient` uses `<bundle id>.kovlet`
    ///     (`<bundle id>.kovlet@<host:port>` for a server other than the default).
    ///   - account: the Keychain account for the key blob.
    ///   - useSecureEnclave: default `SecureEnclave.isAvailable`.
    public init(service: String, account: String = "kovlet.device-key", useSecureEnclave: Bool = SecureEnclave.isAvailable) throws {
        items = KeychainItems(service: service)
        self.account = account
        self.useSecureEnclave = useSecureEnclave
        if let stored = try items.read(account), let m = SecureEnclaveKey.decode(stored, enclave: useSecureEnclave) {
            material = m
        } else {
            material = try SecureEnclaveKey.create(enclave: useSecureEnclave)
            try items.write(account, SecureEnclaveKey.encode(material))
        }
    }

    /// True when the key is held by the Secure Enclave.
    public var isHardwareBacked: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .enclave = material { return true }
        return false
    }

    // MARK: ForeignDeviceKey

    public func publicJwk() -> String {
        lock.lock()
        let x963 = material.publicKey.x963Representation // 0x04 || x (32) || y (32)
        lock.unlock()
        let jwk: [String: String] = [
            "kty": "EC",
            "crv": "P-256",
            "x": base64URL(x963.subdata(in: 1..<33)),
            "y": base64URL(x963.subdata(in: 33..<65)),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: jwk, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    public func sign(message: Data) throws -> Data {
        lock.lock()
        let m = material
        lock.unlock()
        do {
            switch m {
            case .enclave(let k): return try k.signature(for: message).rawRepresentation
            case .software(let k): return try k.signature(for: message).rawRepresentation
            }
        } catch {
            throw KovletClientError(code: "device_key", message: "signing failed: \(error)").ffi
        }
    }

    /// Deletes the key and makes a new one (after `device_revoked`).
    public func rotate() throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            try items.delete(account)
            let fresh = try SecureEnclaveKey.create(enclave: useSecureEnclave)
            try items.write(account, SecureEnclaveKey.encode(fresh))
            material = fresh
        } catch {
            throw KovletClientError.wrap(error, code: "device_key").ffi
        }
    }

    // MARK: Storage

    private static func create(enclave: Bool) throws -> Material {
        if enclave {
            do {
                var cfError: Unmanaged<CFError>?
                guard let access = SecAccessControlCreateWithFlags(
                    nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &cfError
                ) else {
                    throw cfError.map { $0.takeRetainedValue() as Error }
                        ?? KovletClientError(code: "device_key", message: "SecAccessControlCreateWithFlags failed")
                }
                return .enclave(try SecureEnclave.P256.Signing.PrivateKey(accessControl: access))
            } catch {
                // E.g. a macOS process without the entitlements the Secure Enclave
                // needs: fall back to a software key rather than failing sign-in.
            }
        }
        return .software(P256.Signing.PrivateKey())
    }

    private static func encode(_ m: Material) -> Data {
        switch m {
        case .enclave(let k): return Data([enclaveTag]) + k.dataRepresentation
        case .software(let k): return Data([softwareTag]) + k.rawRepresentation
        }
    }

    private static func decode(_ data: Data, enclave: Bool) -> Material? {
        guard let tag = data.first else { return nil }
        let body = data.dropFirst()
        switch tag {
        case enclaveTag:
            // A Secure Enclave blob only opens on the device that made it.
            guard enclave, let k = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: Data(body)) else { return nil }
            return .enclave(k)
        case softwareTag:
            return (try? P256.Signing.PrivateKey(rawRepresentation: Data(body))).map { .software($0) }
        default:
            return nil
        }
    }
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
