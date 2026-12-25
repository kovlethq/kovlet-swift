import Foundation
import KovletFFI

extension Space {
    /// Subscribes to a query (https://kovlet.com/docs/protocol §17.5):
    ///
    ///     let open = try space.subscribe(["todos": ["$": ["where": ["done": false], "limit": 50], "owner": [:]]])
    ///     for await result in open.results() { self.todos = result.data["todos"] ?? [] }
    ///
    /// On a space opened with `openQuery` (and always for end users) the
    /// server sends exactly the rows the query matches and the space's rules
    /// let the session view, then keeps them current. The same query (and
    /// `params`) is the same subscription; it persists across launches until
    /// `unsubscribe()`.
    public func subscribe(_ query: [String: JSONValue], params: [String: JSONValue]? = nil) throws -> LiveQuery {
        let q = try JSONCoding.encode(query)
        let p = try params.map { try JSONCoding.encode($0) }
        let live = try ffiCall { try inner.subscribe(queryJson: q, paramsJson: p) }
        return LiveQuery(inner: live, space: self)
    }

    /// Every subscription of this space and how far it is.
    public var subscriptions: [SubscriptionStatus] {
        (try? JSONCoding.decode([SubscriptionStatus].self, from: inner.subscriptionsJson())) ?? []
    }

    /// Runs a query once over the built-in store, offline too, with the server's matcher.
    public func query(_ query: [String: JSONValue]) throws -> QueryResult {
        let q = try JSONCoding.encode(query)
        return try JSONCoding.decode(QueryResult.self, from: try ffiCall { try inner.query(queryJson: q) })
    }

    /// Runs a query once on the server (`POST /v1/spaces/{space}/query`); `data` holds the assembled tree.
    public func queryRemote(_ query: [String: JSONValue], params: [String: JSONValue]? = nil) async throws -> JSONValue {
        let q = try JSONCoding.encode(query)
        let p = try params.map { try JSONCoding.encode($0) }
        let json = try await ffiAsync { try await inner.queryRemote(queryJson: q, paramsJson: p) }
        return try JSONCoding.decode(JSONValue.self, from: json)
    }

    /// Writes rows all or nothing: the server validates and
    /// applies them together, or rejects them together. They apply locally at
    /// once; if the server rejects the batch, every write rolls back as one
    /// unit (with queued writes to rows it created), `settled()` throws, and
    /// `Event.transaction` reports it. Needs a server that advertises atomic
    /// batches (`welcome.features.atomic`); otherwise it is rejected with
    /// `unsupported_protocol`.
    @discardableResult
    public func transact(_ writes: [Write]) throws -> Transaction {
        let json = try JSONCoding.encode(writes.map(\.json))
        return Transaction(inner: try ffiCall { try inner.transact(writesJson: json) })
    }
}

/// One write of an atomic batch (`Space.transact`).
public enum Write: Sendable, Equatable {
    /// Inserts the row, or updates these fields of it.
    case upsert(table: String, id: String, fields: [String: JSONValue])
    /// Moves the row to the trash.
    case delete(table: String, id: String)
    /// Takes the row out of the trash.
    case restore(table: String, id: String)

    var json: [String: JSONValue] {
        switch self {
        case let .upsert(table, id, fields):
            return ["op": .string("upsert"), "table": .string(table), "id": .string(id), "fields": .object(fields)]
        case let .delete(table, id):
            return ["op": .string("delete"), "table": .string(table), "id": .string(id)]
        case let .restore(table, id):
            return ["op": .string("restore"), "table": .string(table), "id": .string(id)]
        }
    }
}

/// An atomic batch (`Space.transact`).
public final class Transaction: @unchecked Sendable {
    let inner: KovletFFI.KovletTransaction

    init(inner: KovletFFI.KovletTransaction) {
        self.inner = inner
    }

    public var id: String { inner.id() }

    /// `applied` (or `duplicate`) once the server applied the batch; throws its rejection.
    @discardableResult
    public func settled() async throws -> String {
        try await ffiAsync { try await inner.settled() }
    }
}

/// A query subscription (`Space.subscribe`).
public final class LiveQuery: @unchecked Sendable {
    let inner: KovletFFI.KovletLiveQuery
    private let space: Space

    init(inner: KovletFFI.KovletLiveQuery, space: Space) {
        self.inner = inner
        self.space = space
    }

    /// The subscription id (stable per space, query and params).
    public var id: String { inner.id() }

    /// How far it is (`complete`, `error`, `more`); nil once unsubscribed.
    public var status: SubscriptionStatus? {
        inner.statusJson().flatMap { try? JSONCoding.decode(SubscriptionStatus.self, from: $0) }
    }

    /// The result from the built-in store.
    public func result() throws -> QueryResult {
        try JSONCoding.decode(QueryResult.self, from: try ffiCall { try inner.resultJson() })
    }

    /// The result now and after every change. Stop by cancelling the task that
    /// iterates it (that ends the observation, not the subscription).
    public func results() -> AsyncStream<QueryResult> {
        let inner = inner
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let listener = QueryBridge { json in
                if let r = try? JSONCoding.decode(QueryResult.self, from: json) {
                    continuation.yield(r)
                } else {
                    kovletLog.error("Kovlet: a query result did not decode")
                }
            }
            do {
                let observation = try inner.observe(listener: listener)
                continuation.onTermination = { _ in observation.cancel() }
            } catch {
                kovletLog.error("Kovlet: observing a query failed: \(String(describing: error), privacy: .public)")
                continuation.finish()
            }
        }
    }

    /// Ends the subscription: rows only it held leave the store.
    public func unsubscribe() throws {
        try ffiCall { try inner.unsubscribe() }
    }
}

final class QueryBridge: QueryListener, @unchecked Sendable {
    private let handler: @Sendable (String) -> Void
    init(_ handler: @escaping @Sendable (String) -> Void) { self.handler = handler }
    func onResult(resultJson: String) { handler(resultJson) }
}
