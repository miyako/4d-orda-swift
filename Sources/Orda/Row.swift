/// A value read from an entity.
public enum Value: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case text(String)
    case date(Day)
    /// An N->1 relation that was not fetched: only the related key is known.
    case reference(dataclass: String, key: String)
    /// An image, BLOB or 1->N relation left on the server. Read files with `Connection.download`.
    case deferred(uri: String)
    /// A fetched N->1 relation.
    indirect case row(Row)
    /// A fetched 1->N relation.
    case rows([Row])
    /// One value for each entity of a 1->N relation.
    case list([Value])
    /// An object attribute, or an integer that does not fit in `Int64`.
    case json(JSON)
}

/// One entity: its columns, and what 4D needs to write it back.
public struct Row: Sendable, Equatable {
    public let dataclass, key: String
    public let stamp: Int64
    public let values: [String: Value]

    /// Nil if there is no such column.
    public subscript(_ column: String) -> Value? { values[column] }
    public func text(_ column: String) -> String? { if case .text(let s)? = values[column] { s } else { nil } }
    public func int(_ column: String) -> Int64? { if case .int(let n)? = values[column] { n } else { nil } }
    /// Also accepts integers.
    public func double(_ column: String) -> Double? {
        switch values[column] {
        case .double(let d)?: d
        case .int(let n)?: Double(n)
        default: nil
        }
    }
    public func bool(_ column: String) -> Bool? { if case .bool(let b)? = values[column] { b } else { nil } }
    public func date(_ column: String) -> Day? { if case .date(let d)? = values[column] { d } else { nil } }

    /// Sets a relation to this entity, in `insert` or `update`.
    public var reference: JSON { .reference(key) }
    /// This entity as an argument for `Connection.call`.
    public var argument: JSON { ["__DATACLASS": .string(dataclass), "__ENTITY": true, "__KEY": .string(key)] }
}

/// The exposed dataclasses.
public struct Catalog: Sendable {
    public struct Dataclass: Sendable {
        public let key: [String]
        public let attributes: [String: Attribute]
    }
    public struct Attribute: Sendable {
        public let kind, type: String
        /// The dataclass that a relation leads to.
        var target: String { type.hasSuffix("Selection") ? String(type.dropLast("Selection".count)) : type }
    }
    public let dataclasses: [String: Dataclass]
    let bracket: Bool

    init(_ raw: JSON) {
        bracket = raw["properties"]?["supportJSONEntityKey"]?.bool ?? false
        func list(_ v: JSON?) -> [(String, JSON)] { (v?.array ?? []).compactMap { x in x["name"]?.string.map { ($0, x) } } }
        dataclasses = Dictionary(list(raw["dataClasses"]).map { name, d in
            (name, Dataclass(key: list(d["key"]).map(\.0), attributes: Dictionary(list(d["attributes"]).map {
                ($0.0, Attribute(kind: $0.1["kind"]?.string ?? "", type: $0.1["type"]?.string ?? ""))
            }, uniquingKeysWith: { $1 })))
        }, uniquingKeysWith: { $1 })
    }

    /// Follow relations along a dotted path.
    func attribute(_ dataclass: String, _ path: String) -> Attribute? {
        var dataclass = dataclass, found: Attribute?
        for part in path.split(separator: ".") {
            guard let a = dataclasses[dataclass]?.attributes[String(part)] else { return nil }
            (found, dataclass) = (a, a.target)
        }
        return found
    }

    func row(_ dataclass: String, _ raw: JSON, _ columns: [String] = []) throws -> Row {
        guard case .object(let o) = raw else { throw OrdaError(kind: .network, message: "the server did not return an entity") }
        var names = Set(columns.filter { !$0.hasSuffix("*") })
        if names.isEmpty || columns.contains(where: { $0.hasSuffix("*") }) { names.formUnion(o.keys.filter { !$0.hasPrefix("__") && $0 != "uri" }) }
        var values: [String: Value] = [:]
        for name in names {
            var many = false, found = [raw]
            for part in name.split(separator: ".") {
                found = found.flatMap { v -> [JSON] in     // go into an object, or into every entity of a 1->N relation
                    guard let entities = v["__ENTITIES"]?.array else { return [v] }
                    many = true
                    return entities.filter { !$0.isNull }
                }.map { $0[String(part)] ?? .null }
            }
            let a = attribute(dataclass, name)
            values[name] = many ? .list(try found.map { try value(a, $0) }) : try value(a, found[0])
        }
        return Row(dataclass: dataclass, key: raw["__KEY"]?.keyText ?? "", stamp: raw["__STAMP"]?.int ?? 0, values: values)
    }

    private func value(_ a: Attribute?, _ v: JSON) throws -> Value {
        switch v {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let n): return a?.type == "number" ? .double(Double(n)) : .int(n)
        case .double(let d): return .double(d)
        case .bigNumber(let s): return a?.type == "number" ? Double(s).map(Value.double) ?? .json(v) : .json(v)
        case .string(let s): return a?.type == "date" ? Day(parsing: s).map(Value.date) ?? .null : .text(s)
        case .array: return .json(v)
        case .object:
            if let d = v["__deferred"] {
                return d["__KEY"].map { .reference(dataclass: a?.type ?? "", key: $0.keyText) } ?? .deferred(uri: d["uri"]?.string ?? "")
            }
            if let entities = v["__ENTITIES"]?.array { return .rows(try entities.filter { !$0.isNull }.map { try row(a?.target ?? "", $0) }) }
            return a?.kind == "relatedEntity" ? .row(try row(a!.type, v)) : .json(v)
        }
    }

    /// Check attribute names, and give dates their time-zone-free form.
    func encode(_ dataclass: String, _ values: [String: JSON]) throws -> [String: JSON] {
        var out = values
        for (name, v) in values {
            guard let a = dataclasses[dataclass]?.attributes[name] else { throw OrdaError.usage("\(dataclass) has no attribute '\(name)'") }
            if a.type == "date", let s = v.string, let day = Day(parsing: s) { out[name] = .string(day.wire) }
        }
        return out
    }
}
