import Foundation

// The JSON shapes the core sends across the FFI (crates/kovlet), as Codable types.

/// A sync state, the same on every platform.
public enum SyncState: String, Codable, Sendable, Equatable {
    case signedOut = "signed_out"
    case authorizing
    case connecting
    case syncing
    case live
    case offline
    case error
}

/// Writes the server holds back (`quota_exceeded`).
public struct Blocked: Codable, Sendable, Equatable {
    public var code: String
    public var details: JSONValue?
    public var count: Int
}

/// One space's status.
public struct SpaceStatus: Codable, Sendable, Equatable {
    public var state: SyncState
    /// Local writes not yet acknowledged (held ones included).
    public var pending: Int
    public var blocked: Blocked?
    /// A fatal error (state `error`), or the latest non-fatal one.
    public var error: KovletClientError?
    /// When the space last caught up, in milliseconds since the epoch.
    public var lastSyncedAtMs: UInt64?

    public var lastSyncedAt: Date? {
        lastSyncedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    enum CodingKeys: String, CodingKey {
        case state, pending, blocked, error
        case lastSyncedAtMs = "last_synced_at"
    }
}

/// The client's status: one shape on every platform (ADR 0017 §3).
public struct Status: Codable, Sendable, Equatable {
    public var state: SyncState
    public var pending: Int
    public var blocked: Blocked?
    /// Per space, by space ID.
    public var spaces: [String: SpaceStatus]

    public init(state: SyncState = .signedOut, pending: Int = 0, blocked: Blocked? = nil, spaces: [String: SpaceStatus] = [:]) {
        self.state = state
        self.pending = pending
        self.blocked = blocked
        self.spaces = spaces
    }
}

/// Something the app should hear about.
public enum Event: Codable, Sendable, Equatable {
    /// The server rejected a write. It was rolled back (or held, for `quota_exceeded`).
    case rejected(spaceId: String, error: KovletClientError)
    /// A session error (`forbidden`, `schema_proposal_required`, an apply failure, …).
    case error(spaceId: String?, error: KovletClientError)
    /// The workspace's usage, from the first frame that answers hello.
    case usage(spaceId: String, usage: [JSONValue])
    /// `quota_near` warnings from an ack.
    case quota(spaceId: String, warnings: [JSONValue])
    /// An atomic batch (`Space.transact`) settled: `applied` (or `duplicate`),
    /// or `rejected` and rolled back as one unit.
    case transaction(spaceId: String, batchId: String, status: String, failedIndex: Int?, error: KovletClientError?)
    /// An event type this version of the Swift layer doesn't know.
    case unknown(type: String)

    enum CodingKeys: String, CodingKey {
        case type, error, usage, warnings, status
        case spaceId = "space_id"
        case batchId = "batch_id"
        case failedIndex = "failed_index"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "rejected":
            self = .rejected(spaceId: try c.decode(String.self, forKey: .spaceId), error: try c.decode(KovletClientError.self, forKey: .error))
        case "error":
            self = .error(spaceId: try c.decodeIfPresent(String.self, forKey: .spaceId), error: try c.decode(KovletClientError.self, forKey: .error))
        case "usage":
            self = .usage(spaceId: try c.decode(String.self, forKey: .spaceId), usage: try c.decodeIfPresent([JSONValue].self, forKey: .usage) ?? [])
        case "quota":
            self = .quota(spaceId: try c.decode(String.self, forKey: .spaceId), warnings: try c.decodeIfPresent([JSONValue].self, forKey: .warnings) ?? [])
        case "transaction":
            self = .transaction(
                spaceId: try c.decode(String.self, forKey: .spaceId),
                batchId: try c.decode(String.self, forKey: .batchId),
                status: try c.decode(String.self, forKey: .status),
                failedIndex: try c.decodeIfPresent(Int.self, forKey: .failedIndex),
                error: try c.decodeIfPresent(KovletClientError.self, forKey: .error)
            )
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .rejected(spaceId, error):
            try c.encode("rejected", forKey: .type)
            try c.encode(spaceId, forKey: .spaceId)
            try c.encode(error, forKey: .error)
        case let .error(spaceId, error):
            try c.encode("error", forKey: .type)
            try c.encodeIfPresent(spaceId, forKey: .spaceId)
            try c.encode(error, forKey: .error)
        case let .usage(spaceId, usage):
            try c.encode("usage", forKey: .type)
            try c.encode(spaceId, forKey: .spaceId)
            try c.encode(usage, forKey: .usage)
        case let .quota(spaceId, warnings):
            try c.encode("quota", forKey: .type)
            try c.encode(spaceId, forKey: .spaceId)
            try c.encode(warnings, forKey: .warnings)
        case let .transaction(spaceId, batchId, status, failedIndex, error):
            try c.encode("transaction", forKey: .type)
            try c.encode(spaceId, forKey: .spaceId)
            try c.encode(batchId, forKey: .batchId)
            try c.encode(status, forKey: .status)
            try c.encodeIfPresent(failedIndex, forKey: .failedIndex)
            try c.encodeIfPresent(error, forKey: .error)
        case let .unknown(type):
            try c.encode(type, forKey: .type)
        }
    }
}

/// A space this app can reach.
public struct SpaceInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var slug: String
    public var icon: String?
    /// `viewer`, `editor`, …; empty while an admin must still approve (`reason`).
    public var role: String
    public var reason: String?
    public var workspaceId: String
    public var headSeq: Int64

    enum CodingKeys: String, CodingKey {
        case id, name, slug, icon, role, reason
        case workspaceId = "workspace_id"
        case headSeq = "head_seq"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        slug = try c.decodeIfPresent(String.self, forKey: .slug) ?? ""
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        workspaceId = try c.decodeIfPresent(String.self, forKey: .workspaceId) ?? ""
        headSeq = try c.decodeIfPresent(Int64.self, forKey: .headSeq) ?? 0
    }
}

/// `spaces.list()`: the spaces this app can reach.
public struct SpaceList: Codable, Sendable, Equatable {
    public var spaces: [SpaceInfo]
    /// How many of the user's other spaces the app could ask for.
    public var requestable: Int
    public var canCreate: Bool
    public var createBlocked: JSONValue?
    /// True when the server couldn't be reached and this is the last list the client saw.
    public var offline: Bool

    enum CodingKeys: String, CodingKey {
        case spaces, requestable, offline
        case canCreate = "can_create"
        case createBlocked = "create_blocked"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        spaces = try c.decode([SpaceInfo].self, forKey: .spaces)
        requestable = try c.decodeIfPresent(Int.self, forKey: .requestable) ?? 0
        canCreate = try c.decodeIfPresent(Bool.self, forKey: .canCreate) ?? false
        createBlocked = try c.decodeIfPresent(JSONValue.self, forKey: .createBlocked)
        offline = try c.decodeIfPresent(Bool.self, forKey: .offline) ?? false
    }
}

/// One ask in `spaces.requestAccess(...)`.
public struct AccessAsk: Codable, Sendable, Equatable {
    /// `viewer` or `editor`.
    public var role: String
    public var slot: String?
    public var spaceId: String?
    public var suggestedName: String?

    public init(role: String = "editor", slot: String? = nil, spaceId: String? = nil, suggestedName: String? = nil) {
        self.role = role
        self.slot = slot
        self.spaceId = spaceId
        self.suggestedName = suggestedName
    }

    enum CodingKeys: String, CodingKey {
        case role, slot
        case spaceId = "space_id"
        case suggestedName = "suggested_name"
    }
}

/// How a grant request ended.
public struct GrantResult: Codable, Sendable, Equatable {
    /// `approved`, `denied` or `expired`.
    public var status: String
    public var spaces: [Granted]

    public struct Granted: Codable, Sendable, Equatable {
        public var spaceId: String
        public var name: String?
        public var role: String?
        public var slot: String?
        public var created: Bool?

        enum CodingKeys: String, CodingKey {
            case name, role, slot, created
            case spaceId = "space_id"
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(String.self, forKey: .status)
        spaces = try c.decodeIfPresent([Granted].self, forKey: .spaces) ?? []
    }

    enum CodingKeys: String, CodingKey { case status, spaces }
}

/// A device code to show the user (device flow).
public struct DeviceCode: Codable, Sendable, Equatable {
    public var userCode: String
    public var verificationURI: String
    /// Opens the approval page with the code filled in.
    public var verificationURIComplete: String
    /// Seconds until the code expires.
    public var expiresIn: UInt64

    enum CodingKeys: String, CodingKey {
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case verificationURIComplete = "verification_uri_complete"
        case expiresIn = "expires_in"
    }
}

/// The signed-in session, without its tokens (they stay in the Keychain).
public struct Session: Codable, Sendable, Equatable {
    public var clientId: String
    public var machineId: String
    public var userId: String?
    public var workspaceId: String
    /// Bound to this device's key: every use carries a device proof.
    public var deviceBound: Bool
    /// Access-token expiry, in milliseconds since the epoch (refreshed automatically).
    public var expiresAtMs: UInt64
    /// What a PKCE sign-in granted, per slot.
    public var spaces: [String: SlotGrant]
    /// Set while an end user of a public app is signed in (ADR 0021 §2).
    public var endUser: EndUserSession?

    public struct SlotGrant: Codable, Sendable, Equatable {
        public var spaceId: String
        public var role: String?
        enum CodingKeys: String, CodingKey {
            case role
            case spaceId = "space_id"
        }
    }

    enum CodingKeys: String, CodingKey {
        case clientId = "client_id"
        case machineId = "machine_id"
        case userId = "user_id"
        case workspaceId = "workspace_id"
        case deviceBound = "device_bound"
        case expiresAtMs = "expires_at"
        case spaces
        case endUser = "end_user"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        clientId = try c.decodeIfPresent(String.self, forKey: .clientId) ?? ""
        machineId = try c.decodeIfPresent(String.self, forKey: .machineId) ?? ""
        userId = try c.decodeIfPresent(String.self, forKey: .userId)
        workspaceId = try c.decodeIfPresent(String.self, forKey: .workspaceId) ?? ""
        deviceBound = try c.decodeIfPresent(Bool.self, forKey: .deviceBound) ?? false
        expiresAtMs = try c.decodeIfPresent(UInt64.self, forKey: .expiresAtMs) ?? 0
        spaces = try c.decodeIfPresent([String: SlotGrant].self, forKey: .spaces) ?? [:]
        endUser = try c.decodeIfPresent(EndUserSession.self, forKey: .endUser)
    }
}

/// An end user of a public app: a person without a Kovlet account, in one space's directory.
public struct EndUser: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    /// nil for guests.
    public var email: String?
    public var emailVerified: Bool
    public var isGuest: Bool
    /// RFC 3339.
    public var createdAt: String

    enum CodingKeys: String, CodingKey {
        case id, email
        case emailVerified = "email_verified"
        case isGuest = "is_guest"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        emailVerified = try c.decodeIfPresent(Bool.self, forKey: .emailVerified) ?? false
        isGuest = try c.decodeIfPresent(Bool.self, forKey: .isGuest) ?? false
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}

/// What an end user's session is for: one space and app.
public struct EndUserSession: Codable, Sendable, Equatable {
    public var spaceId: String
    public var appId: String
    public var user: EndUser

    enum CodingKeys: String, CodingKey {
        case user
        case spaceId = "space_id"
        case appId = "app_id"
    }
}

/// A finished end-user sign-in. `guestId` is set when a guest signed in with
/// an identity that already belonged to another end user: the session
/// switched to that user, and the app may move the guest's rows itself.
public struct EndUserSignIn: Codable, Sendable, Equatable {
    public var user: EndUser
    public var guestId: String?

    enum CodingKeys: String, CodingKey {
        case user
        case guestId = "guest_id"
    }
}

/// Whether end-user sign-in is on for this app, and how (`kind`: `email`, `oauth`, `id_token`).
public struct EndUserConfig: Codable, Sendable, Equatable {
    public struct Provider: Codable, Sendable, Equatable {
        public var name: String
        public var kind: String
    }

    public var enabled: Bool
    public var providers: [Provider]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        providers = try c.decodeIfPresent([Provider].self, forKey: .providers) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case enabled, providers
    }
}

/// A query subscription's progress (`LiveQuery.status`).
public struct SubscriptionStatus: Codable, Sendable, Equatable {
    public var sub: String
    public var complete: Bool
    /// Rows the subscription holds.
    public var rows: Int
    /// Top-level keys with rows beyond their `limit`.
    public var more: [String: Bool]
    /// Why the server ended it (`invalid_query`, `forbidden`, …).
    public var error: KovletClientError?

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sub = try c.decode(String.self, forKey: .sub)
        complete = try c.decodeIfPresent(Bool.self, forKey: .complete) ?? false
        rows = try c.decodeIfPresent(Int.self, forKey: .rows) ?? 0
        more = try c.decodeIfPresent([String: Bool].self, forKey: .more) ?? [:]
        error = try c.decodeIfPresent(KovletClientError.self, forKey: .error)
    }

    enum CodingKeys: String, CodingKey {
        case sub, complete, rows, more, error
    }
}

/// Paging of one top-level key of a query.
public struct PageInfo: Codable, Sendable, Equatable {
    public var startCursor: String?
    /// Pass as `$.after` for the next page.
    public var endCursor: String?
    public var hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case startCursor = "start_cursor"
        case endCursor = "end_cursor"
        case hasMore = "has_more"
    }
}

/// A query's result: each top-level key is a list of rows (objects with
/// `id`), with links nested (a forward link is an object or null, a reverse
/// link a list).
public struct QueryResult: Codable, Sendable, Equatable {
    public var data: [String: [[String: JSONValue]]]
    public var pageInfo: [String: PageInfo]

    enum CodingKeys: String, CodingKey {
        case data
        case pageInfo = "page_info"
    }
}

/// A started end-user OAuth sign-in (`oauth_begin`).
struct EndUserOAuthRequest: Decodable {
    var url: String
    var state: String
}

/// What `syncOnce(deadline:)` did.
public struct SyncSummary: Codable, Sendable, Equatable {
    /// True when every space caught up and sent its outbox before the deadline.
    public var completed: Bool
    public var status: Status
}

/// A file's state (`files.put`, `files.list`, `file` changes).
public struct FileState: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var path: String
    public var sha256: String
    public var sizeBytes: UInt64
    public var mimeType: String
    public var version: Int64?
    public var deleted: Bool

    enum CodingKeys: String, CodingKey {
        case id, path, sha256, version, deleted
        case sizeBytes = "size_bytes"
        case mimeType = "mime_type"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        sizeBytes = try c.decodeIfPresent(UInt64.self, forKey: .sizeBytes) ?? 0
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? ""
        version = try c.decodeIfPresent(Int64.self, forKey: .version)
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }
}

/// A started PKCE request (`pkce_begin`); passed back verbatim to `pkce_finish`.
struct PkceRequest: Decodable {
    var url: String
    var state: String
    var redirectUri: String

    enum CodingKeys: String, CodingKey {
        case url, state
        case redirectUri = "redirect_uri"
    }
}
