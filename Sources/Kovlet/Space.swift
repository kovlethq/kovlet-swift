import Foundation
import KovletFFI

/// An open space. Writes are synchronous and only enqueue locally; the core
/// sends them when it can.
public final class Space: @unchecked Sendable {
    let inner: KovletFFI.KovletSpace
    // Keeps the client (and its listener) alive while the space is in use.
    private let client: KovletClient

    init(inner: KovletFFI.KovletSpace, client: KovletClient) {
        self.inner = inner
        self.client = client
    }

    public var id: String { inner.id() }

    /// A typed table. `Row` is your `Codable & Identifiable` type with a
    /// `String` id; its other coding keys are the columns.
    ///
    /// Reads and `observe()` need the built-in store (no `store:` in `open`).
    public func table<Row: Codable & Identifiable>(_ name: String, as type: Row.Type = Row.self) -> KovletTable<Row> where Row.ID == String {
        KovletTable(backend: .space(inner), name: name)
    }

    /// This space's status.
    public var status: SpaceStatus? {
        try? JSONCoding.decode(SpaceStatus.self, from: inner.statusJson())
    }

    /// Local writes not yet acknowledged.
    public var pending: Int { Int(inner.pending()) }

    /// Files in this space.
    public var files: Files { Files(space: inner) }
}

/// A typed table (named `KovletTable` so it never clashes with SwiftUI's
/// `Table`): `kovlet.table("todos", as: Todo.self)`, or `space.table(...)`
/// of an open space.
public struct KovletTable<Row: Codable & Identifiable>: @unchecked Sendable where Row.ID == String {
    enum Backend {
        /// A table of a `DataSpace`, bound on the server (works before sign-in).
        case bound(KovletFFI.KovletTable, KovletClient)
        /// A table of an open `Space`.
        case space(KovletFFI.KovletSpace)
    }

    let backend: Backend
    public let name: String

    /// Inserts the row or updates its fields; `row.id` is the row key.
    /// Optional properties that are `nil` are left out of the JSON, so they
    /// don't clear a field: use `update(_:fields:)` with `.null` for that.
    public func upsert(_ row: Row) throws {
        var fields = try JSONCoding.decode([String: JSONValue].self, from: JSONCoding.encode(row))
        fields.removeValue(forKey: "id")
        try update(row.id, fields: fields)
    }

    /// Writes only these fields (a patch). `.null` empties a field.
    public func update(_ id: String, fields: [String: JSONValue]) throws {
        switch backend {
        case let .bound(table, _):
            var row = fields
            row["id"] = .string(id)
            let json = try JSONCoding.encode(row)
            _ = try ffiCall { try table.insert(rowJson: json) }
        case let .space(space):
            let json = try JSONCoding.encode(fields)
            try ffiCall { try space.upsert(table: name, id: id, fieldsJson: json) }
        }
    }

    /// Writes a new row with a random row key (a UUIDv7) and returns the key.
    @discardableResult
    public func insert(fields: [String: JSONValue]) throws -> String {
        switch backend {
        case let .bound(table, _):
            var row = fields
            row.removeValue(forKey: "id")
            let json = try JSONCoding.encode(row)
            return try ffiCall { try table.insert(rowJson: json) }
        case .space:
            let id = UUID().uuidString.lowercased()
            try update(id, fields: fields)
            return id
        }
    }

    /// Moves the row to the trash (Kovlet deletes are soft).
    public func delete(_ id: String) throws {
        switch backend {
        case let .bound(table, _): try ffiCall { try table.delete(id: id) }
        case let .space(space): try ffiCall { try space.delete(table: name, id: id) }
        }
    }

    /// Live rows, ordered by row key. Rows that don't decode as `Row` are skipped.
    /// A table of an open space reads the built-in store.
    public func all() throws -> [Row] {
        let json: String
        switch backend {
        case let .bound(table, _): json = try ffiCall { try table.rows() }
        case let .space(space): json = try ffiCall { try space.rows(table: name) }
        }
        return try KovletTable.decodeRows(json)
    }

    /// One row, or nil. A table of an open space includes trashed rows.
    public func get(_ id: String) throws -> Row? {
        let json: String?
        switch backend {
        case let .bound(table, _): json = try ffiCall { try table.get(id: id) }
        case let .space(space): json = try ffiCall { try space.get(table: name, id: id) }
        }
        guard let json else { return nil }
        return try JSONCoding.decode(Row.self, from: json)
    }

    /// The live rows now and after every change. Stop by cancelling the task
    /// that iterates it.
    ///
    ///     Task { for await rows in todos.observe() { self.todos = rows } }
    public func observe() -> AsyncStream<[Row]> {
        let (backend, name) = (backend, name)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let listener = RowsBridge { json in
                do {
                    continuation.yield(try KovletTable.decodeRows(json))
                } catch {
                    kovletLog.error("Kovlet: rows of \(name, privacy: .public) did not decode: \(String(describing: error), privacy: .public)")
                }
            }
            do {
                let subscription: KovletSubscription
                switch backend {
                case let .bound(table, _): subscription = try table.live(listener: listener)
                case let .space(space): subscription = try space.observe(table: name, listener: listener)
                }
                continuation.onTermination = { _ in subscription.cancel() }
            } catch {
                kovletLog.error("Kovlet: observe \(name, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                continuation.finish()
            }
        }
    }

    static func decodeRows(_ json: String) throws -> [Row] {
        try JSONCoding.decode([Lossy<Row>].self, from: json).compactMap(\.value)
    }
}

/// Files of a space: staged locally, uploaded in the background, verified on download.
public struct Files: @unchecked Sendable {
    let space: KovletFFI.KovletSpace

    /// Stages the bytes and queues the put. Pass `id` to replace an existing file.
    @discardableResult
    public func put(path: String, data: Data, mimeType: String, id: String? = nil) throws -> FileState {
        let json = try ffiCall { try space.filesPut(path: path, bytes: data, mimeType: mimeType, id: id) }
        return try JSONCoding.decode(FileState.self, from: json)
    }

    /// Like `put(path:data:…)`, streaming from a local file.
    @discardableResult
    public func put(path: String, contentsOf fileURL: URL, mimeType: String, id: String? = nil) throws -> FileState {
        let json = try ffiCall { try space.filesPutFile(path: path, localPath: fileURL.path, mimeType: mimeType, id: id) }
        return try JSONCoding.decode(FileState.self, from: json)
    }

    public func move(id: String, to newPath: String) throws {
        try ffiCall { try space.filesMove(id: id, newPath: newPath) }
    }

    public func delete(id: String) throws {
        try ffiCall { try space.filesDelete(id: id) }
    }

    /// Live files in the built-in store.
    public func all() throws -> [FileState] {
        let json = try ffiCall { try space.filesAll() }
        return try JSONCoding.decode([FileState].self, from: json)
    }

    /// Files on the server under `prefix`.
    public func list(prefix: String? = nil) async throws -> [FileState] {
        let json = try await ffiAsync { try await space.filesList(prefix: prefix) }
        return try JSONCoding.decode([FileState].self, from: json)
    }

    /// Downloads to `fileURL`, verifying the SHA-256.
    @discardableResult
    public func download(id: String, to fileURL: URL) async throws -> FileState {
        let json = try await ffiAsync { try await space.filesDownload(id: id, toPath: fileURL.path) }
        return try JSONCoding.decode(FileState.self, from: json)
    }
}
