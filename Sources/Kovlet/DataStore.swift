import Foundation
import KovletFFI

/// The app's own store (ADR 0017 §2). Pass one to `KovletClient.open(_:tables:store:)`
/// and keep reading from your own database (GRDB, Core Data, SQLite, …).
///
/// The contract:
/// 1. Fields are patches: absent columns stay as they are, `null` empties a field.
/// 2. Trashed rows are kept: `delete` marks a row, `restore` unmarks it, and an
///    `upsert` with `deleted: true` updates a row that stays hidden.
/// 3. `apply` is idempotent: a batch may arrive again after a crash.
/// 4. Batches arrive in order, one at a time, on a core thread (not the main
///    thread). Throw to retry later: that space pauses and its cursor does not move.
///
///     final class TodoStore: KovletDataStore {
///         func apply(_ batch: ChangeBatch) throws {
///             try dbQueue.write { db in for change in batch.changes { try TodoRecord.apply(change, in: db) } }
///         }
///     }
public protocol KovletDataStore: AnyObject, Sendable {
    /// Write these changes, in order, atomically if you can.
    func apply(_ batch: ChangeBatch) throws
}

/// A batch of changes for one space, applied in order.
public struct ChangeBatch: Codable, Sendable, Equatable {
    public enum Origin: String, Codable, Sendable {
        /// Ops from other clients (or this client's own ops replayed in a delta).
        case remote
        /// This client's own write (write-through), or its replay after a crash.
        case local
        /// A full catch-up; the last batch has `complete == true`.
        case snapshot
        /// The server rejected a write; these are the server's values.
        case rollback
    }

    public var spaceId: String
    public var origin: Origin
    public var changes: [Change]
    /// Snapshot only: the last batch of the snapshot (any purges come before it).
    public var complete: Bool

    public init(spaceId: String, origin: Origin, changes: [Change], complete: Bool = false) {
        self.spaceId = spaceId
        self.origin = origin
        self.changes = changes
        self.complete = complete
    }

    enum CodingKeys: String, CodingKey {
        case origin, changes, complete
        case spaceId = "space_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        spaceId = try c.decode(String.self, forKey: .spaceId)
        origin = try c.decode(Origin.self, forKey: .origin)
        changes = try c.decode([Change].self, forKey: .changes)
        complete = try c.decodeIfPresent(Bool.self, forKey: .complete) ?? false
    }
}

/// One change for the app's store, already merged by the core: apply it as given.
/// Encoded as JSON with a `kind` tag, the same on every platform.
public enum Change: Codable, Sendable, Equatable {
    /// Write these fields (a patch; `.null` empties a field). `deleted` is the row's trash state.
    case upsert(table: String, id: String, fields: [String: JSONValue], deleted: Bool)
    /// Move the row to the app's trash; keep its values.
    case delete(table: String, id: String)
    /// Take the row out of the trash.
    case restore(table: String, id: String)
    /// The row no longer exists for this client: drop it.
    case purge(table: String, id: String)
    /// File metadata only; fetch the bytes with `space.files.download(id:to:)`.
    case file(FileState)
    /// A table's schema changed; `nil` when the table was dropped.
    case schema(table: String, schema: RemoteTableSchema?)
    /// A change kind this version of the Swift layer doesn't know. Ignore it.
    case unknown(kind: String)

    enum CodingKeys: String, CodingKey {
        case kind, table, id, fields, deleted, file, schema
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "upsert":
            self = .upsert(
                table: try c.decode(String.self, forKey: .table),
                id: try c.decode(String.self, forKey: .id),
                fields: try c.decodeIfPresent([String: JSONValue].self, forKey: .fields) ?? [:],
                deleted: try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
            )
        case "delete":
            self = .delete(table: try c.decode(String.self, forKey: .table), id: try c.decode(String.self, forKey: .id))
        case "restore":
            self = .restore(table: try c.decode(String.self, forKey: .table), id: try c.decode(String.self, forKey: .id))
        case "purge":
            self = .purge(table: try c.decode(String.self, forKey: .table), id: try c.decode(String.self, forKey: .id))
        case "file":
            self = .file(try c.decode(FileState.self, forKey: .file))
        case "schema":
            self = .schema(table: try c.decode(String.self, forKey: .table), schema: try c.decodeIfPresent(RemoteTableSchema.self, forKey: .schema))
        default:
            self = .unknown(kind: kind)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .upsert(table, id, fields, deleted):
            try c.encode("upsert", forKey: .kind)
            try c.encode(table, forKey: .table)
            try c.encode(id, forKey: .id)
            try c.encode(fields, forKey: .fields)
            try c.encode(deleted, forKey: .deleted)
        case let .delete(table, id):
            try c.encode("delete", forKey: .kind)
            try c.encode(table, forKey: .table)
            try c.encode(id, forKey: .id)
        case let .restore(table, id):
            try c.encode("restore", forKey: .kind)
            try c.encode(table, forKey: .table)
            try c.encode(id, forKey: .id)
        case let .purge(table, id):
            try c.encode("purge", forKey: .kind)
            try c.encode(table, forKey: .table)
            try c.encode(id, forKey: .id)
        case let .file(file):
            try c.encode("file", forKey: .kind)
            try c.encode(file, forKey: .file)
        case let .schema(table, schema):
            try c.encode("schema", forKey: .kind)
            try c.encode(table, forKey: .table)
            try c.encode(schema, forKey: .schema)
        case let .unknown(kind):
            try c.encode(kind, forKey: .kind)
        }
    }

    /// The table a row or schema change touches.
    public var table: String? {
        switch self {
        case let .upsert(table, _, _, _), let .delete(table, _), let .restore(table, _), let .purge(table, _), let .schema(table, _):
            return table
        case .file, .unknown:
            return nil
        }
    }
}

/// Bridges a `KovletDataStore` to the generated `ForeignDataStore`.
final class DataStoreBridge: ForeignDataStore, @unchecked Sendable {
    private let store: KovletDataStore

    init(_ store: KovletDataStore) {
        self.store = store
    }

    func apply(batchJson: String) throws {
        do {
            let batch = try JSONCoding.decode(ChangeBatch.self, from: batchJson)
            try store.apply(batch)
        } catch {
            throw KovletClientError.wrap(error, code: "apply_failed").ffi
        }
    }
}
