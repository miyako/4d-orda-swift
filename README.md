# ORDA for Swift

Query and update a 4D datastore from Swift, over REST. PDO-style API, 4D query syntax, no SQL.
**Unofficial; not affiliated with 4D.** Prototype: not yet verified against a real 4D server.

Swift 5.9 or later. Built and tested with Swift 6.1 on Linux; **not yet built on macOS or iOS**. On Apple platforms it
uses only system frameworks, elsewhere also `swift-crypto`.

```swift
import Orda

let db = try await Connection(URL(string: "https://host")!, credentials: ["name": "Henry", "password": .string(password)],
                              session: FileSession(folder.appendingPathComponent("4d-session")))
let rows = try await db.query("Employee", Query("salary > :min AND employer.name === :co", ["min": 20000, "co": "Acme"],
                              columns: ["ID", "lastName", "employer.name"], order: "lastName"))
for try await row in rows { print(row.text("lastName") ?? "") }

let row = try await db.get("Employee", "42")
do { _ = try await db.update(row, ["salary": 52000]) }
catch let e as OrdaError where e.kind == .stale { /* someone saved it first */ }

let rich = try await db.select("Employee", Query("salary > 20000"))   // kept on the server while in use
let both = try await rich.intersection(paris)    // also union, subtracting, filter, order(by:), intersects
```

- `Connection` is an actor, and can be used from any task.
- On iOS, put the session in Application Support, not in Documents, and exclude it from backups.
- Files are sent from, and received into, file URLs, without loading them into memory.
- In 4D: enable *Expose as REST server*, use force login, and write an exposed `authentify()` that calls
  `Session.setPrivileges()`. Without force login, every exposed table is open to anyone.
- `=` treats `@` as a wildcard, even in bound values. Use `===` for exact matches.
- 4D has no standard "wrong password" reply. Check the login result, or expect an authentication error from the first
  read.
- In services, pass a saved session, so that workers share one 4D session and licence. Each server and login gets its
  own file beside the path you give. Keep that folder private: the files are logins. With a saved session, login
  happens at the first request that needs it, not when connecting.
- The protocol rules, limits and open questions are in [`4d-orda-spec`](https://github.com/miyako/4d-orda-spec).

## Tests

    swift test        # also needs python3, for the mock server

`Tests/OrdaTests/spec/` is a copy of `conformance/` from [`4d-orda-spec`](https://github.com/miyako/4d-orda-spec).
