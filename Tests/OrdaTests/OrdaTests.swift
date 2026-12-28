import Foundation
import XCTest

@testable import Orda
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private let henry: JSON = ["name": "Henry", "password": "123"]
private let folder = Bundle.module.resourceURL!.appendingPathComponent("spec")

private func assertThrows<T>(_ kind: OrdaError.Kind, line: UInt = #line, _ work: () async throws -> T) async {
    do {
        _ = try await work()
        XCTFail("expected \(kind), but nothing was thrown", line: line)
    } catch let e as OrdaError { XCTAssertEqual(e.kind, kind, "\(e)", line: line) } catch { XCTFail("expected \(kind), got \(error)", line: line) }
}

final class VectorTests: XCTestCase {
    func testVectors() async throws {
        let v = try XCTUnwrap(JSON(parsing: Data(contentsOf: folder.appendingPathComponent("vectors.json"))))
        func cases(_ name: String) -> [JSON] { v[name]!.array! }
        for c in cases("bind") { XCTAssertEqual(try Wire.bind(c["filter"]!.string!, c["params"]), c["query"]!.string!, "\(c["name"]!)") }
        for c in cases("bind_errors") { await assertThrows(.usage) { try Wire.bind(c["filter"]!.string!, c["params"]) } }
        for c in cases("entity_path") {
            XCTAssertEqual(Wire.entityPath(c["dataclass"]!.string!, c["key"]!.keyText, bracket: c["style"] == "bracket"), c["path"]!.string!)
        }
        for c in cases("decode_date") { XCTAssertEqual(c["in"]!.string.flatMap(Day.init(parsing:))?.description, c["out"]!.string, "\(c)") }
        for c in cases("encode_date") { XCTAssertEqual(Day(parsing: c["in"]!.string!)?.wire, c["out"]!.string) }
        let kinds: [String: OrdaError.Kind] = ["ServerError": .server, "StaleEntityError": .stale, "LockedError": .locked, "AuthError": .auth, "NoLicenseError": .noLicense]
        for c in cases("errors") {
            var got: OrdaError.Kind?
            do { try OrdaError.check(Int(c["status"]!.int!), c["body"]!) } catch let e as OrdaError { got = e.kind }
            XCTAssertEqual(got, c["raises"]!.string.map { kinds[$0]! }, "\(c["name"]!)")
        }
    }

    func testJSON() throws {
        func parse(_ s: String) -> JSON? { JSON(parsing: s.utf8) }
        XCTAssertEqual(parse(#" {"a":[1,-2.5e1,true,null],"b":"\u00e9\ud83d\ude00\n\"/"} "#), ["a": [1, -25.0, true, nil], "b": "é😀\n\"/"])
        XCTAssertEqual(parse("[9223372036854775807,9223372036854775808]"), [.int(.max), .bigNumber("9223372036854775808")])
        for bad in ["", "{", "[1,]", "{\"a\"}", "tru", "1 2", "\"", "\"\\u12\"", "-", String(repeating: "[", count: 5000)] { XCTAssertNil(parse(bad), bad) }
        let awkward: JSON = ["z": 1, "a": ["O'Re\"illy", "C:\\", "\u{1}é😀", 0.1, 1e300]]
        XCTAssertEqual(parse(awkward.description), awkward)
        XCTAssertTrue(awkward.description.hasPrefix(#"{"a":["O\u0027Re\u0022illy""#))
    }

    func testPBKDF2() {
        // RFC 7914, section 11
        XCTAssertEqual(pbkdf2(password: Data("passwd".utf8), salt: Data("salt".utf8), rounds: 1).prefix(8).map { hex($0, 2) }.joined(), "55ac046e56e3089f")
        XCTAssertEqual(pbkdf2(password: Data("Password".utf8), salt: Data("NaCl".utf8), rounds: 80000).prefix(8).map { hex($0, 2) }.joined(), "4ddcd8f60b98be21")
    }

    func testNames() async {
        for bad in ["", "a b", "a.", "1a", "a/b"] { await assertThrows(.usage) { try Wire.name(bad) } }
        XCTAssertNoThrow(try Wire.order("a desc, b.c  ASC,d"))
        await assertThrows(.usage) { try Wire.order("a desc x") }
        XCTAssertNoThrow(try Wire.bind("a = 'open AND é = :é", ["é": 1]))
    }
}

/// Scenarios against the mock server, as a current and as an older 4D. Needs python3 on macOS or Linux.
#if os(macOS) || os(Linux)
final class LiveTests: XCTestCase {
    private struct Mock: Sendable {
        let url: URL
        func control(_ what: String, _ field: String = "seats") async throws -> Int {
            let (data, _) = try await URLSession.shared.data(from: url.appendingPathComponent("mock/\(what)"))
            return Int(JSON(parsing: data)![field]!.int!)
        }
        func open(_ credentials: JSON = henry, _ session: FileSession? = nil) async throws -> Connection {
            try await Connection(url, credentials: credentials, session: session)
        }
        /// Sets are released by a task, a moment after the last reference goes away.
        func assertSets(_ n: Int, line: UInt = #line) async throws {
            var now = try await control("state", "sets")
            for _ in 0..<100 {
                if now == n { break }
                try await Task.sleep(nanoseconds: 20_000_000)
                now = try await control("state", "sets")
            }
            XCTAssertEqual(now, n, "sets held", line: line)
        }
    }

    private func live(_ test: (Mock, Connection) async throws -> Void) async throws {
        for flag in [[], ["--legacy"]] {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["python3", folder.appendingPathComponent("mock4d.py").path, "0"] + flag
            p.standardOutput = out
            try p.run()
            defer { p.terminate() }
            let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
            let mock = Mock(url: URL(string: line.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: " ").last!)!)
            try await test(mock, mock.open())
        }
    }
    private func ids(_ rows: Rows) async throws -> [Int64] { try await rows.all().map { $0.int("ID")! } }

    func testReading() async throws {
        try await live { mock, db in
            func readAll() async throws -> [Row] {
                let rows = try await db.query("Employee", Query("salary > :min", ["min": 2000], columns: ["ID", "lastName", "employer.name", "hired"], order: "salary desc", page: 10))
                XCTAssertEqual(rows.count, 23)
                return try await rows.all()
            }
            let all = try await readAll()
            XCTAssertEqual(all.map { $0.int("ID") }, (3...25).reversed())
            XCTAssertEqual(all[0].values, ["ID": .int(25), "lastName": .text("Smith"), "employer.name": .text("Globex"), "hired": .date(Day(2020, 2, 25))])
            let some = try await ids(db.query("Employee", Query(order: "ID", limit: 10, offset: 3, page: 4)))
            XCTAssertEqual(some, Array(4...13))
            for name in ["O'Reilly", "Quote\"d", "Élan", "Back\\"] {
                let row = try await db.query("Employee", Query("lastName = :1", [.string(name)], limit: 1)).all()[0]
                XCTAssertEqual(row.text("lastName"), name)
            }
            let loose = try await db.query("Employee", Query("email = :1", ["@"])).count, exact = try await db.query("Employee", Query("email === :1", ["@"])).count
            XCTAssertEqual([loose, exact], [25, 0])
            let onDay = try await ids(db.query("Employee", Query("hired = :d", ["d": JSON(Day(2020, 2, 7))])))
            XCTAssertEqual(onDay, [7])

            let row = try await db.get("Employee", "1")
            XCTAssertEqual(row["employer"], .reference(dataclass: "Company", key: "2"))
            XCTAssertEqual(row["photo"], .null)
            XCTAssertEqual(row.double("salary"), 1000)
            guard case .row(let employer)? = try await db.get("Employee", "1", ["employer.*"])["employer"] else { return XCTFail("employer.*") }
            XCTAssertEqual(employer.text("name"), "Globex")
            guard case .list(let days)? = try await db.get("Company", "1", ["staff.hired"])["staff.hired"] else { return XCTFail("staff.hired") }
            XCTAssertEqual([days.count == 12, days[0] == .date(Day(2020, 2, 2))], [true, true])
            guard case .deferred? = try await db.get("Company", "1")["staff"] else { return XCTFail("staff") }

            let sum = try await db.compute(.sum, of: "salary", in: "Employee", "salary <= :1", [3000])
            XCTAssertEqual(sum, 6000)
            let names = try await db.distinct("name", in: "Company")
            XCTAssertEqual(names, ["Acme", "Globex"])
            let plan = try await db.explain("Employee", "salary > :1", [1000])
            XCTAssertEqual(plan.path["steps"]?[0]?["recordsfounds"], 24)
            await assertThrows(.server) { try await db.query("Employee", Query("nope = 1")) }
            await assertThrows(.usage) { try await db.query("Emp/loyee") }
            await assertThrows(.usage) { try await db.query("Employee", Query(nil, [1])) }
            try await mock.assertSets(0)
            for try await _ in try await db.query("Employee", Query(page: 3)) { break }
            try await mock.assertSets(0)
        }
    }

    func testWriting() async throws {
        try await live { mock, db in
            let row = try await db.insert("Employee", ["lastName": "New", "hired": JSON(Day(2026, 12, 26)), "employer": .reference("1")])
            XCTAssertEqual(row.date("hired"), Day(2026, 12, 26))
            XCTAssertEqual(row["employer"], .reference(dataclass: "Company", key: "1"))
            let newer = try await db.update(row, ["lastName": "Newer"])
            await assertThrows(.stale) { try await db.update(row, ["lastName": "Lost"]) }
            try await db.delete(newer)
            await assertThrows(.usage) { try await db.insert("Employee", ["nope": 1]) }

            var one = try await db.get("Employee", "1")
            let first = one
            await assertThrows(.server) { try await db.save([.update(first, ["salary": 9]), .update(newer, ["salary": 9])], in: "Employee") }
            one = try await db.get("Employee", "1")
            XCTAssertEqual(one.double("salary"), 1000)
            let saved = try await db.save([.update(one, ["salary": 1000]), .insert(["lastName": "Extra"])], in: "Employee")
            XCTAssertEqual(saved.count, 2)
            one = try await db.update(saved[0], ["badge": JSON(Int64.max)])
            XCTAssertEqual(one.int("badge"), .max)
            let badge = try await db.query("Employee", Query("badge = :1", [9_007_199_254_740_995])).count
            XCTAssertEqual(badge, 1)
            try await db.deleteAll("Employee", where: "salary > :1", [20000])
            let left = try await db.query("Employee").count
            XCTAssertEqual(left, 21)
            await assertThrows(.usage) { try await db.deleteAll("Employee", where: " ") }

            let results = try await [db.call("headcount", on: .dataclass("Employee")), db.call("describe", on: .entity(one)), db.call("echo", [one.argument])]
            XCTAssertEqual(results, [21, "Employee 1", [one.argument]])

            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("in"), target = dir.appendingPathComponent("out")
            let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 13) })
            try data.write(to: source)
            _ = try await mock.control("expire")        // the first upload is refused, and must be sent again whole
            one = try await db.update(one, ["photo": db.upload(source, isImage: true)])
            guard case .deferred(let uri)? = one["photo"] else { return XCTFail("photo") }
            try await db.download(uri, to: target)
            XCTAssertEqual(try Data(contentsOf: target), data)
            await assertThrows(.server) { try await db.download("/rest/Employee(999)/photo", to: target) }
            XCTAssertEqual(try Data(contentsOf: target), data, "an error leaves the file alone")
        }
    }

    func testSelections() async throws {
        try await live { mock, db in
            func read(_ s: Selection) async throws -> [Int64] { try await self.ids(s.rows(["ID"], page: 4)) }
            func scope() async throws {
                let rich = try await db.select("Employee", Query("salary > :1", [15000], order: "ID"))
                let acme = try await db.select("Employee", Query("employer.name === :1", ["Acme"]))
                for _ in 0..<2 {
                    let got = try await read(rich)
                    XCTAssertEqual(got, Array(16...25))
                }
                let both = try await read(rich.intersection(acme)), rest = try await read(rich.subtracting(acme))
                XCTAssertEqual(both, [16, 18, 20, 22, 24])
                XCTAssertEqual(rest, [17, 19, 21, 23, 25])
                let either = try await rich.union(acme).count
                XCTAssertEqual(either, 17)
                let meets = try await [rich.intersects(acme), rich.intersects(db.select("Employee", Query("salary < 3000")))]
                XCTAssertEqual(meets, [true, false])
                let back = try await self.ids(rich.order(by: "ID desc").rows(limit: 3, offset: 2, page: 2))
                XCTAssertEqual(back, [23, 22, 21])
                let few = try await read(rich.filter("ID <= :max", ["max": 17]))
                XCTAssertEqual(few, [16, 17])
                let head = try await db.call("headcount", on: .selection(rich))
                XCTAssertEqual(head, 10)
                try await db.delete(db.get("Employee", "20"))
                let after = try await [rich.count, read(rich).count, rich.clean().count]
                XCTAssertEqual(after, [10, 9, 9])
                let company = try await db.select("Company")
                await assertThrows(.usage) { try await acme.union(company) }
            }
            try await scope()
            try await mock.assertSets(0)
        }
    }

    func testSessions() async throws {
        try await live { mock, db in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let keep = FileSession(dir.appendingPathComponent("s"))
            func saved() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.count == 34 }.count }
            _ = try await mock.open(henry, keep).catalog()
            XCTAssertEqual(try saved(), 0, "a guest read is not a login")
            for _ in 0..<5 { _ = try await mock.open(["password": "123", "name": "Henry"], keep).get("Employee", "1") }
            XCTAssertEqual(try saved(), 1)
            let seats = try await mock.control("state")
            XCTAssertEqual(seats, 2)
            await assertThrows(.auth) { try await mock.open(["name": "Henry", "password": "wrong"], keep).get("Employee", "1") }
            XCTAssertEqual(try saved(), 1, "a failed login leaves nothing behind")
            await assertThrows(.noLicense) { try await mock.open(["name": "Alice", "password": "123"], keep).get("Employee", "1") }

            let row = try await db.get("Employee", "1")
            try await db.lock(row)
            let other = try await mock.open(henry, keep)
            await assertThrows(.locked) { try await other.update(row, ["salary": 5]) }
            _ = try await mock.control("expire")
            await assertThrows(.auth) { try await db.get("Employee", "1") }

            for shared in [true, false] {
                _ = try await mock.control("reset")
                var many: [Connection] = []
                for _ in 0..<12 { many.append(shared ? try await mock.open(henry, keep) : db) }
                _ = try await mock.control("expire")
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for c in many { group.addTask { _ = try await c.get("Employee", "1") } }
                    try await group.waitForAll()
                }
                let seats = try await mock.control("state")
                XCTAssertEqual(seats, 1, "one login for twelve tasks")
            }
            _ = try await mock.control("reset")
            _ = try await other.get("Employee", "1")
            try await other.logOut()
            XCTAssertEqual(try saved(), 0)
            let result = try await mock.open(["name": "x", "password": "no"]).loginResult
            XCTAssertEqual(result, "Wrong password")
        }
    }

    /// The server drops a kept-alive connection without answering: a write must be sent once, and reported.
    func testLostWrites() async throws {
        let p = Process(), out = Pipe(), log = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", folder.appendingPathComponent("drop.py").path]
        p.standardOutput = out
        p.standardError = log
        try p.run()
        defer { p.terminate() }
        let port = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let writes: [(Connection) async throws -> Void] = [
            { _ = try await $0.call("write", [1]) },
            { try await $0.logOut() },
            { _ = try await $0.upload(Data("data".utf8)) },
        ]
        for write in writes {
            let db = try await Connection(URL(string: "http://127.0.0.1:\(port)")!)
            _ = try await db.catalog()      // leaves a connection open
            await assertThrows(.network) { try await write(db) }
        }
        p.terminate()
        let sent = String(decoding: log.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(sent.components(separatedBy: "POST ").count - 1, writes.count)
    }

    func testFailures() async throws {
        await assertThrows(.network) { try await Connection(URL(string: "http://127.0.0.1:1")!, credentials: henry) }
        await assertThrows(.usage) { try await Connection(URL(string: "http://user:pass@host")!) }
        await assertThrows(.usage) { try await Connection(URL(string: "http://host")!, credentials: henry, session: FileSession(path: "/nowhere/s")) }
    }
}
#endif
