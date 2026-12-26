import Foundation

/// A JSON value. Integers keep every digit, which Foundation does not promise. Write literals: `["min": 20000]`.
public enum JSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    /// An integer that does not fit in `Int64`, as text.
    case bigNumber(String)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    public init(_ v: Bool) { self = .bool(v) }
    public init<T: BinaryInteger>(_ v: T) { self = Int64(exactly: v).map(JSON.int) ?? .bigNumber(String(v)) }
    public init(_ v: Double) { self = .double(v) }
    public init(_ v: String) { self = .string(v) }
    public init(_ v: [JSON]) { self = .array(v) }
    /// A day, as a filter value, a function argument or an attribute.
    public init(_ v: Day) { self = .string("\(v)T00:00:00Z") }
    /// Sets a relation, in `insert` or `update`, to the entity with this key.
    public static func reference(_ key: String) -> JSON { ["__KEY": .string(key)] }

    public subscript(_ name: String) -> JSON? { if case .object(let o) = self { o[name] } else { nil } }
    public subscript(_ index: Int) -> JSON? { if case .array(let a) = self, a.indices.contains(index) { a[index] } else { nil } }
    public var string: String? { if case .string(let s) = self { s } else { nil } }
    public var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var int: Int64? { if case .int(let n) = self { n } else { nil } }
    public var double: Double? {
        switch self {
        case .double(let d): d
        case .int(let n): Double(n)
        default: nil
        }
    }
    public var array: [JSON]? { if case .array(let a) = self { a } else { nil } }
    var isNull: Bool { self == .null }
    /// Text for a key, which 4D sends as a string or a number.
    var keyText: String {
        switch self {
        case .string(let s), .bigNumber(let s): s
        case .int(let n): String(n)
        default: ""
        }
    }
}

extension JSON: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral v: Bool) { self = .bool(v) }
    public init(integerLiteral v: Int64) { self = .int(v) }
    public init(floatLiteral v: Double) { self = .double(v) }
    public init(stringLiteral v: String) { self = .string(v) }
    public init(arrayLiteral v: JSON...) { self = .array(v) }
    public init(dictionaryLiteral v: (String, JSON)...) { self = .object(Dictionary(v, uniquingKeysWith: { $1 })) }
}

// MARK: - Writing

extension JSON: CustomStringConvertible {
    /// Compact JSON in plain ASCII, with object keys in order.
    public var description: String {
        var out = ""
        write(to: &out)
        return out
    }

    /// 4D wraps `$params` in '...', so quotes inside strings are always written as \u escapes.
    private func write(to out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let n): out += String(n)
        case .double(let d): out += d.isFinite ? "\(d)" : "null"
        case .bigNumber(let s): out += s
        case .string(let s): JSON.write(s, to: &out)
        case .array(let a):
            out += "["
            for (i, v) in a.enumerated() {
                if i > 0 { out += "," }
                v.write(to: &out)
            }
            out += "]"
        case .object(let o):
            out += "{"
            for (i, k) in o.keys.sorted().enumerated() {
                if i > 0 { out += "," }
                JSON.write(k, to: &out)
                out += ":"
                o[k]!.write(to: &out)
            }
            out += "}"
        }
    }

    private static func write(_ s: String, to out: inout String) {
        out += "\""
        for u in s.utf16 {
            switch u {
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x20...0x7E where u != 0x22 && u != 0x27: out.unicodeScalars.append(Unicode.Scalar(UInt8(u)))
            default: out += "\\u" + hex(u, 4)
            }
        }
        out += "\""
    }
}

func hex(_ n: some BinaryInteger, _ width: Int, uppercase: Bool = false) -> String {
    let s = String(n, radix: 16, uppercase: uppercase)
    return String(repeating: "0", count: max(0, width - s.count)) + s
}

// MARK: - Reading

extension JSON {
    /// Nil if the data is not JSON.
    public init?(parsing data: some Sequence<UInt8>) {
        var p = Parser(bytes: Array(data))
        guard let v = p.value(depth: 0) else { return nil }
        p.space()
        guard p.i == p.bytes.count else { return nil }
        self = v
    }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0
        var next: UInt8? { i < bytes.count ? bytes[i] : nil }

        mutating func space() { while let c = next, c == 0x20 || (0x09...0x0D).contains(c) { i += 1 } }
        mutating func take(_ c: Character) -> Bool {
            space()
            guard next == c.asciiValue else { return false }
            i += 1
            return true
        }
        mutating func word(_ w: String, _ v: JSON) -> JSON? {
            guard bytes[i...].starts(with: w.utf8) else { return nil }
            i += w.utf8.count
            return v
        }

        mutating func value(depth: Int) -> JSON? {
            space()
            guard depth < 200, let c = next else { return nil }
            switch c {
            case UInt8(ascii: "{"):
                i += 1
                var o: [String: JSON] = [:]
                if take("}") { return .object(o) }
                repeat {
                    space()
                    guard let k = text(), take(":"), let v = value(depth: depth + 1) else { return nil }
                    o[k] = v
                } while take(",")
                return take("}") ? .object(o) : nil
            case UInt8(ascii: "["):
                i += 1
                var a: [JSON] = []
                if take("]") { return .array(a) }
                repeat {
                    guard let v = value(depth: depth + 1) else { return nil }
                    a.append(v)
                } while take(",")
                return take("]") ? .array(a) : nil
            case UInt8(ascii: "\""): return text().map(JSON.string)
            case UInt8(ascii: "t"): return word("true", .bool(true))
            case UInt8(ascii: "f"): return word("false", .bool(false))
            case UInt8(ascii: "n"): return word("null", .null)
            default: return number()
            }
        }

        mutating func number() -> JSON? {
            let start = i
            while let c = next, (0x30...0x39).contains(c) || "+-.eE".utf8.contains(c) { i += 1 }
            let s = String(decoding: bytes[start..<i], as: UTF8.self)
            if let n = Int64(s) { return .int(n) }
            guard let d = Double(s) else { return nil }
            return s.utf8.contains { ".eE".utf8.contains($0) } ? .double(d) : .bigNumber(s)
        }

        mutating func text() -> String? {
            guard next == UInt8(ascii: "\"") else { return nil }
            i += 1
            var out: [UInt8] = []
            while let c = next {
                i += 1
                if c == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
                guard c == UInt8(ascii: "\\") else {
                    out.append(c)
                    continue
                }
                guard let e = next else { return nil }
                i += 1
                switch e {
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "u"):
                    guard let first = unit() else { return nil }
                    var units = [first]
                    if UTF16.isLeadSurrogate(first), bytes[i...].starts(with: [0x5C, 0x75]) {
                        i += 2
                        guard let second = unit() else { return nil }
                        units.append(second)
                    }
                    out += Array(String(decoding: units, as: UTF16.self).utf8)
                default: out.append(e)
                }
            }
            return nil
        }

        mutating func unit() -> UInt16? {
            guard i + 4 <= bytes.count, let n = UInt16(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16) else { return nil }
            i += 4
            return n
        }
    }
}
