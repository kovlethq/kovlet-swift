import Foundation

/// A column type for a declared table.
///
///     .string, .number, .boolean, .datetime, .json, .fileRef, .ref("lists"), .string.optional
public struct ColumnType: Sendable, Equatable {
    /// `string`, `number`, `boolean`, `datetime`, `json`, `ref` or `file_ref`.
    public var type: String
    public var isOptional: Bool
    /// The referenced table, for `ref`.
    public var refTable: String?

    public init(type: String, isOptional: Bool = false, refTable: String? = nil) {
        self.type = type
        self.isOptional = isOptional
        self.refTable = refTable
    }

    public static let string = ColumnType(type: "string")
    public static let number = ColumnType(type: "number")
    public static let boolean = ColumnType(type: "boolean")
    /// An ISO 8601 timestamp (a Swift `Date` in Codable rows).
    public static let datetime = ColumnType(type: "datetime")
    public static let json = ColumnType(type: "json")
    /// A file ID in the same space.
    public static let fileRef = ColumnType(type: "file_ref")
    /// A row ID in `table`.
    public static func ref(_ table: String) -> ColumnType { ColumnType(type: "ref", refTable: table) }

    /// The same type, but the column may be empty.
    public var optional: ColumnType {
        var c = self
        c.isOptional = true
        return c
    }

    var jsonValue: JSONValue {
        var o: [String: JSONValue] = ["type": .string(type)]
        if isOptional { o["optional"] = .bool(true) }
        if let refTable { o["ref_table"] = .string(refTable) }
        return .object(o)
    }
}

/// A table the app declares when it opens a space (`subscribe.schema`).
///
///     TableSchema("todos", ["title": .string, "done": .boolean])
///
/// Columns keep the order they are written in (sent as `order`). The row ID is
/// not a column: it lives in the record's `id`.
public struct TableSchema: Sendable, Equatable {
    public struct Column: Sendable, Equatable {
        public var name: String
        public var type: ColumnType

        public init(_ name: String, _ type: ColumnType) {
            self.name = name
            self.type = type
        }
    }

    public var name: String
    public var columns: [Column]

    public init(_ name: String, _ columns: KeyValuePairs<String, ColumnType>) {
        self.name = name
        self.columns = columns.map { Column($0.key, $0.value) }
    }

    public init(_ name: String, columns: [Column]) {
        self.name = name
        self.columns = columns
    }

    /// `{"columns": {...}, "order": [...]}`.
    var jsonValue: JSONValue {
        var cols: [String: JSONValue] = [:]
        for c in columns { cols[c.name] = c.type.jsonValue }
        return .object(["columns": .object(cols), "order": .array(columns.map { .string($0.name) })])
    }

    /// `{"todos": {"columns": {...}, "order": [...]}, ...}`, as `KovletClient.open` takes it.
    static func tablesJSON(_ tables: [TableSchema]) throws -> String {
        var m: [String: JSONValue] = [:]
        for t in tables { m[t.name] = t.jsonValue }
        return try JSONCoding.encode(JSONValue.object(m))
    }
}

/// A table's schema as the server reports it (`schema` changes).
public struct RemoteTableSchema: Codable, Sendable, Equatable {
    public struct Column: Codable, Sendable, Equatable {
        public var type: String
        public var optional: Bool?
        public var refTable: String?

        enum CodingKeys: String, CodingKey {
            case type, optional
            case refTable = "ref_table"
        }
    }

    public var columns: [String: Column]
    public var order: [String]?
    public var version: Int64?
}
