import Foundation

/// A calendar day without a time zone, the way 4D stores dates.
public struct Day: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let year, month, day: Int
    public init(_ year: Int, _ month: Int, _ day: Int) { (self.year, self.month, self.day) = (year, month, day) }
    /// The day of a moment in a calendar's time zone.
    public init(_ date: Date, in calendar: Calendar = .current) {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        self.init(c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
    public var components: DateComponents { DateComponents(year: year, month: month, day: day) }
    public var description: String { "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))" }
    public static func < (a: Day, b: Day) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }

    var wire: String { "\(day)!\(month)!\(year)" }
    init?(parsing text: String) {
        let bang = text.split(separator: "!", omittingEmptySubsequences: false).map { Int($0) }
        let iso = text.trimmingCharacters(in: ["!"]).prefix(10).split(separator: "-").map { Int($0) }
        guard let y = bang.count == 3 ? bang[2] : iso.count == 3 ? iso[0] : nil,
            let m = bang.count == 3 ? bang[1] : iso[1], let d = bang.count == 3 ? bang[0] : iso[2],
            y > 0, (1...12).contains(m), (1...31).contains(d) else { return nil }
        self.init(y, m, d)
    }
    private func pad(_ n: Int, _ width: Int) -> String { String(repeating: "0", count: max(0, width - String(n).count)) + String(n) }
}

/// Encoding rules shared by every ORDA client; checked against Tests/OrdaTests/spec/vectors.json.
enum Wire {
    /// Percent-encode everything but RFC 3986 unreserved characters.
    static func pct(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: out.unicodeScalars.append(Unicode.Scalar(b))
            default: out += "%" + hex(b, 2, uppercase: true)
            }
        }
        return out
    }

    private static func isLetter(_ c: Unicode.Scalar) -> Bool { c == "_" || c.properties.isAlphabetic }
    private static func isDigit(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) }
    private static func isIdent(_ s: some StringProtocol) -> Bool {
        guard let first = s.unicodeScalars.first else { return false }
        return isLetter(first) && s.unicodeScalars.allSatisfy { isLetter($0) || isDigit($0) }
    }
    private static func isPath(_ s: some StringProtocol) -> Bool { s.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { isIdent($0) } }

    static func name(_ s: String) throws -> String {
        guard isIdent(s) else { throw OrdaError.usage("invalid name '\(s)'") }
        return pct(s)
    }
    static func attribute(_ s: String) throws -> String {
        guard isPath(s) else { throw OrdaError.usage("invalid attribute '\(s)'") }
        return pct(s)
    }
    static func attributes(_ columns: [String]) throws -> [String] {
        for c in columns where c != "*" && !isPath(c.hasSuffix(".*") ? String(c.dropLast(2)) : c) { throw OrdaError.usage("invalid column '\(c)'") }
        return columns.isEmpty || columns == ["*"] ? [] : ["$attributes=" + columns.map(pct).joined(separator: ",")]
    }
    static func order(_ order: String?) throws -> [String] {
        guard let order, !order.isEmpty else { return [] }
        for part in order.split(separator: ",", omittingEmptySubsequences: false) {
            let words = part.split(separator: " ")
            guard let path = words.first, isPath(path), words.count == 1 || words.count == 2 && ["asc", "desc"].contains(words[1].lowercased()) else {
                throw OrdaError.usage("invalid order '\(part)'")
            }
        }
        return ["$orderby='\(pct(order))'"]
    }

    /// The `$filter`/`$params` query string. `params` is nil, an array, or an object of named values.
    static func bind(_ filter: String, _ params: JSON?) throws -> String {
        var values: [JSON] = []
        var named: [String: JSON]?
        switch params {
        case nil, .null: break
        case .array(let a): values = a
        case .object(let o): named = o
        default: throw OrdaError.usage("params must be a JSON array or object")
        }
        let given = named?.count ?? values.count
        var slots: [String: Int] = [:], used: Set<Int> = []
        var text = String.UnicodeScalarView()
        let s = Array(filter.unicodeScalars)
        var i = 0
        func add(_ c: Unicode.Scalar) { text.append(contentsOf: c == "'" ? "\\u0027".unicodeScalars : c == "\"" ? "\\u0022".unicodeScalars : String.UnicodeScalarView([c])) }
        while i < s.count {
            if s[i] == "'" || s[i] == "\"", let end = s[(i + 1)...].firstIndex(of: s[i]) {
                s[i...end].forEach(add)
                i = end + 1
                continue
            }
            var end = i + 1
            if s[i] == ":", end < s.count {
                let digits = isDigit(s[end])
                while end < s.count, isDigit(s[end]) || !digits && isLetter(s[end]) { end += 1 }
            }
            guard end > i + 1 else {
                add(s[i])
                i += 1
                continue
            }
            var word = String.UnicodeScalarView()
            word.append(contentsOf: s[(i + 1)..<end])
            let name = String(word)
            if let n = Int(name), named == nil, n >= 1, n <= given {
                used.insert(n)
                text.append(contentsOf: ":\(n)".unicodeScalars)
            } else if let v = named?[name], !isDigit(s[i + 1]) {
                if slots[name] == nil {
                    values.append(v)
                    slots[name] = values.count
                }
                text.append(contentsOf: ":\(slots[name]!)".unicodeScalars)
            } else {
                throw OrdaError.usage("no value for placeholder :\(name)")
            }
            i = end
        }
        guard slots.count + used.count == given else { throw OrdaError.usage("some bound values are not used by the filter") }
        return "$filter='\(pct(String(text)))'" + (values.isEmpty ? "" : "&$params='\(pct(JSON.array(values).description))'")
    }
    static func optionalBind(_ filter: String?, _ params: JSON?) throws -> [String] {
        if let filter, !filter.isEmpty { return [try bind(filter, params)] }
        guard params == nil else { throw OrdaError.usage("values were bound but there is no filter") }
        return []
    }

    static func entityPath(_ dataclass: String, _ key: String, bracket: Bool) -> String {
        guard bracket else { return "\(pct(dataclass))(\(pct(key)))" }
        var esc = ""
        for c in key.unicodeScalars {
            if c.value < 32 || c.value == 127 || "'&\"()[]/\\".unicodeScalars.contains(c) { esc += "\\u" + hex(c.value, 4, uppercase: true) }
            else { esc.unicodeScalars.append(c) }
        }
        return "\(pct(dataclass))[\(pct(esc))]"
    }

    static func setID(_ body: JSON) -> String? {
        body["__ENTITYSET"]?.string?.split(separator: "?").first?.split(separator: "/").last.map(String.init)
    }
}
