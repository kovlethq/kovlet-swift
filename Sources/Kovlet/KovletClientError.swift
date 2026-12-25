import Foundation
import KovletFFI

/// Every error the Kovlet core reports, decoded from `KovletError.Failed(code:reason:json:)`.
///
/// `code` is a protocol error code (https://kovlet.com/docs/protocol §12) or a client-side one
/// (`network`, `storage`, `config`, `invalid_json`, `cancelled`, …).
public struct KovletClientError: Error, LocalizedError, Codable, Sendable, Equatable {
    public var code: String
    public var message: String
    /// What to do about it, when the server or the core knows.
    public var hint: String?
    public var details: JSONValue?
    /// The rejected mutation, for `rejected` events.
    public var mutationId: String?
    /// The HTTP status, for REST errors.
    public var status: Int?

    public init(code: String, message: String, hint: String? = nil, details: JSONValue? = nil,
                mutationId: String? = nil, status: Int? = nil) {
        self.code = code
        self.message = message
        self.hint = hint
        self.details = details
        self.mutationId = mutationId
        self.status = status
    }

    /// `details.reason`, e.g. `device_revoked`.
    public var reason: String? { details?["reason"]?.stringValue }

    public var errorDescription: String? {
        hint.map { "\(message) (\($0))" } ?? message
    }

    enum CodingKeys: String, CodingKey {
        case code, message, hint, details, status
        case mutationId = "mutation_id"
    }
}

extension KovletClientError {
    init(_ error: KovletError) {
        switch error {
        case let .Failed(code, message, json):
            if let full = try? JSONDecoder().decode(KovletClientError.self, from: Data(json.utf8)) {
                self = full
            } else {
                self.init(code: code, message: message)
            }
        }
    }

    /// Wraps any error a Swift seam throws so it crosses the FFI with a code.
    static func wrap(_ error: Error, code: String) -> KovletClientError {
        if let e = error as? KovletClientError { return e }
        if let e = error as? KovletError { return KovletClientError(e) }
        return KovletClientError(code: code, message: String(describing: error))
    }

    /// The error as the core expects it from a foreign seam (`to_core` reads `json`).
    var ffi: KovletError {
        let json = (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return .Failed(code: code, reason: message, json: json)
    }
}

/// Runs a synchronous FFI call and maps `KovletError` to `KovletClientError`.
func ffiCall<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let e as KovletError {
        throw KovletClientError(e)
    }
}

/// Runs an async FFI call and maps `KovletError` to `KovletClientError`.
func ffiAsync<T>(_ body: () async throws -> T) async throws -> T {
    do {
        return try await body()
    } catch let e as KovletError {
        throw KovletClientError(e)
    }
}
