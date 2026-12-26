import Foundation

/// What to read. Only `filter` uses 4D's query syntax.
public struct Query: Sendable {
    /// Such as `salary > :min AND employer.name === :co`. Nil matches every entity.
    public var filter: String?
    /// An object for `:name` placeholders, or an array for `:1`, `:2`.
    public var params: JSON?
    /// Such as `lastName`, `employer.name` or `employer.*`. All storage attributes if empty.
    public var columns: [String]
    /// Such as `lastName desc, ID`.
    public var order: String?
    public var limit: Int?
    public var offset: Int
    /// Entities per request.
    public var page: Int
    /// How many seconds the server keeps an unused result.
    public var timeout: Int

    public init(_ filter: String? = nil, _ params: JSON? = nil, columns: [String] = [], order: String? = nil,
                limit: Int? = nil, offset: Int = 0, page: Int = 100, timeout: Int = 600) {
        (self.filter, self.params, self.columns, self.order) = (filter, params, columns, order)
        (self.limit, self.offset, self.page, self.timeout) = (limit, offset, page, timeout)
    }
    func filterAndOrder() throws -> [String] { try Wire.optionalBind(filter, params) + Wire.order(order) }
}

/// An entity set on the server, released when the last reference to it goes away.
final class EntitySet: Sendable {
    let id, dataclass: String
    private let db: Connection
    init(_ id: String, _ dataclass: String, _ db: Connection) { (self.id, self.dataclass, self.db) = (id, dataclass, db) }
    deinit {
        let (id, dataclass, db) = (id, dataclass, db)       // deinit cannot wait, so a task does
        Task { await db.release(set: id, of: dataclass) }
    }
}

/// The rows of a query: read them with `for try await`.
///
/// Pages after the first come from an entity set held by the server, so the result does not shift while it is being
/// read. The set is released soon after this value and its iterators go away.
public struct Rows: AsyncSequence, Sendable {
    public typealias Element = Row
    let db: Connection
    let dataclass: String
    let query: Query
    let first: [JSON]
    let held: EntitySet?
    /// The number of matching entities, whatever the limit.
    public let count: Int

    public func makeAsyncIterator() -> Iterator { Iterator(rows: self) }

    /// All the rows.
    public func all() async throws -> [Row] {
        var out: [Row] = []
        for try await row in self { out.append(row) }
        return out
    }

    public struct Iterator: AsyncIteratorProtocol {
        private let db: Connection, dataclass: String, query: Query, end: Int
        private var held: EntitySet?
        private var buffer: ArraySlice<JSON>
        private var next: Int

        init(rows r: Rows) {
            (db, dataclass, query, held) = (r.db, r.dataclass, r.query, r.held)
            buffer = r.first[...]
            end = Swift.min(r.count, r.query.limit.map { r.query.offset + $0 } ?? r.count)
            next = r.query.offset + (r.first.isEmpty ? end : r.first.count)
        }

        public mutating func next() async throws -> Row? {
            while true {
                while let raw = buffer.popFirst() {
                    // Entities deleted since the set was built come back null.
                    if let key = raw["__KEY"], !key.isNull { return try await db.catalog().row(dataclass, raw, query.columns) }
                }
                guard next < end else {
                    held = nil
                    return nil
                }
                guard let held else { throw OrdaError.usage("the server did not return an entity set; use limit and page") }
                let body = try await db.request(Request(path: "\(Wire.name(dataclass))/$entityset/\(held.id)",
                    query: Wire.attributes(query.columns) + ["$skip=\(next)", "$top=\(Swift.min(query.page, end - next))"]))
                let list = body["__ENTITIES"]?.array ?? []
                buffer = list[...]
                next = list.isEmpty ? end : next + list.count
            }
        }
    }
}

/// A result held on the server, to be read, narrowed, sorted and combined many times.
///
/// Every operation returns a new selection and leaves this one as it was. The server's copy is released soon after the
/// last use of the value.
public struct Selection: Sendable {
    let db: Connection
    let held: EntitySet
    let timeout: Int
    /// Entities when the selection was made. Includes any deleted since; see `clean()`.
    public let count: Int
    public var dataclass: String { held.dataclass }
    /// The entity set's id on the server.
    public var id: String { held.id }
    /// This selection as an argument for `Connection.call`. Keep the selection alive during the call.
    public var argument: JSON { ["__DATASET": .string(id), "__ENTITIES": true] }

    static func make(_ db: Connection, _ dataclass: String, path: String, timeout: Int, _ query: [String]) async throws -> Selection {
        let body = try await db.request(Request(path: path, query: query + ["$method=entityset", "$timeout=\(timeout)", "$skip=0", "$top=1"]))
        guard let id = Wire.setID(body) else { throw OrdaError(kind: .network, message: "the server did not return an entity set") }
        return Selection(db: db, held: EntitySet(id, dataclass, db), timeout: timeout, count: Int(body["__COUNT"]?.int ?? 0))
    }
    private func path() throws -> String { "\(try Wire.name(dataclass))/$entityset/\(id)" }
    private func derive(_ query: [String]) async throws -> Selection {
        try await Self.make(db, dataclass, path: path(), timeout: timeout, query)
    }
    private func with(_ op: String, _ other: Selection) throws -> [String] {
        guard db === other.db, dataclass == other.dataclass else { throw OrdaError.usage("both selections must come from this connection and from \(dataclass)") }
        return ["$logicOperator=\(op)", "$otherCollection=\(other.id)"]
    }

    /// The entities that also match.
    public func filter(_ filter: String, _ params: JSON? = nil) async throws -> Selection { try await derive([Wire.bind(filter, params)]) }
    public func order(by order: String) async throws -> Selection { try await derive(Wire.order(order)) }
    /// Without the entities deleted since it was made.
    public func clean() async throws -> Selection { try await derive(["$clean=true"]) }
    public func intersection(_ other: Selection) async throws -> Selection { try await derive(with("AND", other)) }
    public func union(_ other: Selection) async throws -> Selection { try await derive(with("OR", other)) }
    public func subtracting(_ other: Selection) async throws -> Selection { try await derive(with("EXCEPT", other)) }

    /// Whether both hold at least one common entity. Creates nothing on the server.
    public func intersects(_ other: Selection) async throws -> Bool {
        let body = try await db.request(Request(path: path(), query: with("INTERSECT", other)))
        return (body["result"] ?? body).bool ?? false
    }

    /// Read the entities in the selection's order.
    public func rows(_ columns: [String] = [], limit: Int? = nil, offset: Int = 0, page: Int = 100) async throws -> Rows {
        try await db.rows(dataclass, Query(columns: columns, limit: limit, offset: offset, page: page), from: held)
    }
}
