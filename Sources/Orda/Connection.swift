import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct Request: Sendable {
    enum Body: Sendable { case none, json(JSON), data(Data), file(URL) }
    var post = false
    var path: String
    var query: [String] = []
    var body = Body.none
    var headers: [String: String] = [:]
    /// Where a successful reply goes, unread.
    var sink: URL?
    /// Log in on a 401, and save a session that has proved to work.
    var renew = true
}

/// One item of `Connection.save`.
public enum Change: Sendable {
    case insert([String: JSON])
    case update(Row, [String: JSON])
}

/// What an exposed function is called on.
public enum Target: Sendable {
    case datastore
    /// A dataclass, or the selection of all its entities.
    case dataclass(String)
    case singleton(String)
    case entity(Row)
    case selection(Selection)
}

/// One 4D session.
public actor Connection {
    private let root, login: String
    private let credentials: JSON?
    private let http: URLSession
    private var store: SessionFile?
    private var cookies: SessionFile.Cookies = [:], saved: SessionFile.Cookies = [:]
    private var locks: Set<String> = []
    private var known: Catalog?
    private var oldRelease = false
    private var renewing = false, waiting: [CheckedContinuation<Void, Never>] = []

    /// What the login function returned, or nil if a stored session was used. 4D has no standard "wrong password"
    /// reply, so check it yourself or expect an `.auth` error from the first read.
    public private(set) var loginResult: JSON?

    /// Connect to a 4D web server such as `https://host:443`.
    ///
    /// - Parameters:
    ///   - credentials: The argument given to the login function. Nil connects without logging in.
    ///   - login: The exposed datastore function that logs in. `directory` uses the deprecated `$directory/login`, with
    ///     `username` and `password` in the credentials.
    ///   - session: Shares one 4D session between processes and launches. With it, login happens at the first request
    ///     that needs it, and only if no usable session is stored. Without it, login happens here.
    ///   - configuration: Replaces the default, for example to change time limits. Its cookie settings are not used.
    public init(_ url: URL, credentials: JSON? = nil, login: String = "authentify", session: FileSession? = nil,
                configuration: URLSessionConfiguration = .ephemeral) async throws {
        guard ["http", "https"].contains(url.scheme ?? ""), url.host != nil, url.user == nil, url.query == nil else {
            throw OrdaError.usage("the URL must look like https://host:port, without credentials in it")
        }
        var text = url.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        (root, self.login, self.credentials) = (text + "/rest/", login, credentials)
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        http = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        if let session {
            let store = try await session.open(identity: JSON.array([.string(root), .string(login), credentials ?? .null]).description)
            self.store = store
            saved = store.load()
            cookies = saved
        } else if credentials != nil {
            try await logIn()
        }
    }

    deinit { http.finishTasksAndInvalidate() }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_: URLSession, task: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    }

    // MARK: transport

    private func send(_ r: Request) async throws -> (Int, JSON) {
        let target = root + r.path + (r.query.isEmpty ? "" : "?" + r.query.joined(separator: "&"))
        // URL allows brackets only in their percent-encoded form.
        guard let url = URL(string: target.replacingOccurrences(of: "[", with: "%5B").replacingOccurrences(of: "]", with: "%5D")) else {
            throw OrdaError.usage("invalid URL: \(target)")
        }
        var m = URLRequest(url: url)
        m.httpMethod = r.post ? "POST" : "GET"
        for (k, v) in r.headers { m.setValue(v, forHTTPHeaderField: k) }
        let sent = cookies
        if !sent.isEmpty { m.setValue(sent.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie") }
        if case .json = r.body { m.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        else if r.post { m.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type") }

        var data = Data(), file: URL?
        let response: URLResponse
        do {
            switch r.body {
            case .file(let f): (data, response) = try await http.upload(for: m, fromFile: f)
            case .data(let d): (data, response) = try await http.upload(for: m, from: d)
            case .json(let j): (data, response) = try await http.upload(for: m, from: Data(j.description.utf8))
            case .none where r.post: (data, response) = try await http.upload(for: m, from: Data())
            case .none where r.sink != nil:
                let (f, reply) = try await http.download(for: m)
                (file, response) = (f, reply)
            case .none: (data, response) = try await http.data(for: m)
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw OrdaError(kind: .network, message: "/rest/\(r.path): \(error.localizedDescription)")
        }
        defer { if let file { try? FileManager.default.removeItem(at: file) } }
        guard let reply = response as? HTTPURLResponse else { throw OrdaError(kind: .network, message: "this is not an HTTP server") }
        if cookies == sent, let line = reply.value(forHTTPHeaderField: "Set-Cookie") {
            // else someone has logged in meanwhile, and this is a late guest cookie
            for c in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": line], for: url) { cookies[c.name] = c.value }
        }
        if let file {
            if reply.statusCode == 200, let sink = r.sink {
                do {
                    if FileManager.default.fileExists(atPath: sink.path) { try FileManager.default.removeItem(at: sink) }
                    try FileManager.default.moveItem(at: file, to: sink)
                } catch { throw OrdaError.usage("cannot write \(sink.path): \(error.localizedDescription)") }
                return (200, .null)
            }
            data = (try? Data(contentsOf: file)) ?? Data()
        }
        let blank = data.allSatisfy { $0 == 0x20 || (0x09...0x0D).contains($0) }
        return (reply.statusCode, blank ? [:] : JSON(parsing: data) ?? .string(String(decoding: data, as: UTF8.self)))
    }

    private func attempt(_ r: Request) async throws -> (Int, JSON) {
        let reply = try await send(r)
        // Save a session only after a request that a guest could not have made. A 401 hands out a guest cookie, and
        // $catalog answers guests too; neither proves that the login worked.
        if let store, r.renew, reply.0 == 200, cookies != saved, !r.path.hasPrefix("$catalog/$") {
            store.save(cookies)
            saved = cookies
        }
        return reply
    }

    func request(_ r: Request) async throws -> JSON {
        let used = cookies
        var (status, body) = try await attempt(r)
        if status == 401, r.renew, credentials != nil {
            if !locks.isEmpty {
                locks = []
                throw OrdaError(kind: .auth, message: "the 4D session ended and its record locks are gone", httpStatus: 401, payload: body)
            }
            // One login at a time, in this process and in others. An actor alone does not do this: it lets other calls
            // in at every await.
            if renewing { await withCheckedContinuation { waiting.append($0) } } else { renewing = true }
            defer { if waiting.isEmpty { renewing = false } else { waiting.removeFirst().resume() } }
            let lock = try await store?.lock()
            defer { lock?.unlock() }
            if let shared = store?.load(), !shared.isEmpty { (cookies, saved) = (shared, shared) }
            // Someone may have just opened a session: try it before opening another.
            if cookies != used { (status, body) = try await attempt(r) }
            if status == 401 {
                try await logIn()
                saved = [:]
                (status, body) = try await attempt(r)
            }
        }
        try OrdaError.check(status, body)
        return body
    }

    private func logIn() async throws {
        var r = Request(post: true, path: "$directory/login", renew: false)
        if login == "directory" {
            r.headers = ["username-4D": credentials?["username"]?.string ?? "", "password-4D": credentials?["password"]?.string ?? ""]
        } else {
            r.path = "$catalog/\(try Wire.name(login))"
            r.body = .json([credentials ?? .null])
        }
        let body = try await request(r)
        loginResult = Self.unwrap(body)
    }

    /// End the server session. Undocumented: it is the request 4D's own web client sends. Letting a connection go
    /// leaves its session open, for reuse, until it times out.
    public func logOut() async throws {
        _ = try await request(Request(post: true, path: "$infos", renew: false))
        (cookies, saved) = ([:], [:])
        store?.clear()
    }

    // MARK: schema

    /// The exposed dataclasses. Read once.
    public func catalog() async throws -> Catalog {
        if let known { return known }
        let c = Catalog(try await request(Request(path: "$catalog/$all")))
        known = c
        return c
    }

    private func entity(_ dataclass: String, _ key: String) async throws -> String {
        _ = try Wire.name(dataclass)
        return Wire.entityPath(dataclass, key, bracket: try await catalog().bracket)
    }

    // MARK: reading

    /// Run a filter.
    public func query(_ dataclass: String, _ query: Query = Query()) async throws -> Rows { try await rows(dataclass, query, from: nil) }

    func rows(_ dataclass: String, _ q: Query, from source: EntitySet?) async throws -> Rows {
        guard q.page > 0, q.limit ?? 1 > 0, q.offset >= 0 else { throw OrdaError.usage("page and limit must be at least 1, and offset must not be negative") }
        var path = try Wire.name(dataclass)
        var options: [String] = []
        if let source { path += "/$entityset/\(source.id)" } else { options = try q.filterAndOrder() + ["$method=entityset", "$timeout=\(q.timeout)"] }
        options += try Wire.attributes(q.columns) + ["$skip=\(q.offset)", "$top=\(min(q.page, q.limit ?? q.page))"]
        let body = try await request(Request(path: path, query: options))
        return Rows(db: self, dataclass: dataclass, query: q, first: body["__ENTITIES"]?.array ?? [],
                    held: source ?? Wire.setID(body).map { EntitySet($0, dataclass, self) }, count: Int(body["__COUNT"]?.int ?? 0))
    }

    /// Keep a result on the server, to use more than once. The query's columns, limit, offset and page are not used.
    public func select(_ dataclass: String, _ query: Query = Query()) async throws -> Selection {
        try await Selection.make(self, dataclass, path: Wire.name(dataclass), timeout: query.timeout, query.filterAndOrder())
    }

    /// Read one entity by primary key.
    public func get(_ dataclass: String, _ key: String, _ columns: [String] = []) async throws -> Row {
        let body = try await request(Request(path: entity(dataclass, key), query: Wire.attributes(columns)))
        return try await catalog().row(dataclass, body, columns)
    }

    public enum Aggregate: String, Sendable { case sum, average, min, max, count }

    public func compute(_ function: Aggregate, of attribute: String, in dataclass: String, _ filter: String? = nil, _ params: JSON? = nil) async throws -> JSON {
        try await request(Request(path: "\(Wire.name(dataclass))/\(Wire.attribute(attribute))",
                                  query: ["$compute=\(function.rawValue)"] + Wire.optionalBind(filter, params)))
    }

    /// The different values of one attribute. Without a limit, 4D's default applies.
    public func distinct(_ attribute: String, in dataclass: String, _ filter: String? = nil, _ params: JSON? = nil, limit: Int? = nil) async throws -> [JSON] {
        try await request(Request(path: "\(Wire.name(dataclass))/\(Wire.attribute(attribute))",
                                  query: ["$distinct=true"] + Wire.optionalBind(filter, params) + (limit.map { ["$top=\($0)"] } ?? []))).array ?? []
    }

    /// Run a filter and return its plan as given, and its path as executed, with times and counts.
    public func explain(_ dataclass: String, _ filter: String, _ params: JSON? = nil) async throws -> (plan: JSON, path: JSON) {
        let body = try await request(Request(path: Wire.name(dataclass), query: [Wire.bind(filter, params), "$queryplan=true", "$querypath=true", "$top=1"]))
        return (body["__queryPlan"] ?? .null, body["__queryPath"] ?? .null)
    }

    // MARK: writing

    private func encode(_ dataclass: String, _ change: Change) async throws -> JSON {
        let catalog = try await catalog()
        switch change {
        case .insert(let values): return .object(try catalog.encode(dataclass, values))
        case .update(let row, let values):
            guard !row.key.isEmpty, row.dataclass == dataclass else { throw OrdaError.usage("the row to update must have been read from \(dataclass)") }
            var item = try catalog.encode(dataclass, values)
            item["__KEY"] = .string(row.key)
            item["__STAMP"] = .int(row.stamp)
            return .object(item)
        }
    }

    private func save(_ dataclass: String, _ body: JSON, atomic: Bool) async throws -> JSON {
        try await request(Request(post: true, path: Wire.name(dataclass), query: ["$method=update"] + (atomic ? ["$atomic=true"] : []), body: .json(body)))
    }

    /// Create an entity and return it as saved. Set a relation with `.reference(key)`.
    public func insert(_ dataclass: String, _ values: [String: JSON]) async throws -> Row {
        let body = try await save(dataclass, encode(dataclass, .insert(values)), atomic: false)
        return try await catalog().row(dataclass, body)
    }

    /// Save changes to a row read earlier. Throws a `.stale` error if someone changed it since.
    public func update(_ row: Row, _ values: [String: JSON]) async throws -> Row {
        let body = try await save(row.dataclass, encode(row.dataclass, .update(row, values)), atomic: false)
        return try await catalog().row(row.dataclass, body)
    }

    /// Insert and update entities of one dataclass in one request. If atomic, all or none are saved. Otherwise an error
    /// does not mean that nothing was saved; look at its payload.
    public func save(_ changes: [Change], in dataclass: String, atomic: Bool = true) async throws -> [Row] {
        guard !changes.isEmpty else { return [] }
        var items: [JSON] = []
        for c in changes { items.append(try await encode(dataclass, c)) }
        let body = try await save(dataclass, .array(items), atomic: atomic)
        let catalog = try await catalog()
        return try (body.array ?? body["__ENTITIES"]?.array ?? [body]).map { try catalog.row(dataclass, $0) }
    }

    public func delete(_ row: Row) async throws {
        _ = try await request(Request(post: true, path: entity(row.dataclass, row.key), query: ["$method=delete"]))
    }

    /// Delete every entity that matches. The filter must not be empty.
    public func deleteAll(_ dataclass: String, where filter: String, _ params: JSON? = nil) async throws {
        guard filter.contains(where: { !$0.isWhitespace }) else { throw OrdaError.usage("deleteAll needs a filter") }
        _ = try await request(Request(post: true, path: Wire.name(dataclass), query: [Wire.bind(filter, params), "$method=delete"]))
    }

    /// Lock an entity for other sessions and 4D processes until `unlock` or the end of the session.
    public func lock(_ row: Row) async throws {
        _ = try await request(Request(path: entity(row.dataclass, row.key), query: ["$lock=true"]))
        locks.insert("\(row.dataclass) \(row.key)")
    }
    public func unlock(_ row: Row) async throws {
        _ = try await request(Request(path: entity(row.dataclass, row.key), query: ["$lock=false"]))
        locks.remove("\(row.dataclass) \(row.key)")
    }

    /// Send a file. The result can be saved into an image or BLOB attribute.
    public func upload(_ file: URL, isImage: Bool = false) async throws -> JSON { try await upload(.file(file), isImage) }
    /// Send data already in memory. The result can be saved into an image or BLOB attribute.
    public func upload(_ data: Data, isImage: Bool = false) async throws -> JSON { try await upload(.data(data), isImage) }
    private func upload(_ body: Request.Body, _ isImage: Bool) async throws -> JSON {
        let reply = try await request(Request(post: true, path: "$upload", query: [isImage ? "$rawPict=true" : "$binary=true"], body: body))
        return ["ID": reply["ID"] ?? .null]
    }

    /// Save an image or BLOB to a file, replacing it, given the URI in `Value.deferred`. An error leaves the file alone.
    public func download(_ uri: String, to file: URL) async throws {
        guard let start = uri.range(of: "/rest/")?.upperBound else { throw OrdaError.usage("unexpected URI '\(uri)'") }
        let parts = uri[start...].split(separator: "?", maxSplits: 1).map(String.init)
        _ = try await request(Request(path: parts[0], query: Array(parts.dropFirst()), sink: file))
    }

    // MARK: server functions

    /// Run an exposed 4D function. See `Row.argument` and `Selection.argument` for passing entities.
    public func call(_ function: String, on target: Target = .datastore, _ args: [JSON] = []) async throws -> JSON {
        let f = try Wire.name(function)
        let path = switch target {
        case .datastore: "$catalog/\(f)"
        case .dataclass(let c): "\(try Wire.name(c))/\(f)"
        case .singleton(let c): "$singleton/\(try Wire.name(c))/\(f)"
        case .entity(let row): "\(try await entity(row.dataclass, row.key))/\(f)"
        case .selection(let s): "\(try Wire.name(s.dataclass))/\(f)/$entityset/\(s.id)"
        }
        let body = try await request(Request(post: true, path: path, body: .json(.array(args))))
        withExtendedLifetime(target) {}     // keeps a selection from being released during the call
        return Self.unwrap(body)
    }

    /// Turn an entity returned by `call` into a `Row`.
    public func row(from entity: JSON) async throws -> Row {
        guard let c = entity["__DATACLASS"]?.string ?? entity["__entityModel"]?.string, entity["__KEY"] != nil else { throw OrdaError.usage("this is not an entity") }
        return try await catalog().row(c, entity)
    }

    private static func unwrap(_ body: JSON) -> JSON {
        if case .object(let o) = body, o.count == 1, let result = o["result"] { result } else { body }
    }

    /// Cleanup only: a set that is not released expires by itself.
    func release(set id: String, of dataclass: String) async {
        guard let c = try? Wire.name(dataclass) else { return }
        if !oldRelease {
            do {
                _ = try await request(Request(post: true, path: "\(c)/$entityset/$release", body: .json([.string(id)]), renew: false))
                return
            } catch let e as OrdaError where e.kind == .server { oldRelease = true }     // added in 4D 21 R4
            catch { return }
        }
        _ = try? await request(Request(path: "\(c)/$entityset/\(id)", query: ["$method=release"], renew: false))
    }
}
