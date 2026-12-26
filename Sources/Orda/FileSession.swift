import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Keeps 4D session cookies between processes and launches, so that each does not take a licence.
///
/// Every server and login pair gets its own file, `path`.<id>. The id is derived from the full credentials with a
/// random key kept in `path`.key, so a wrong password can never find someone else's session. A session is only
/// written once 4D has accepted a request made with it.
public struct FileSession: Sendable {
    let path: String
    public init(path: String) { self.path = path }
    public init(_ url: URL) { self.path = url.path }

    func open(identity: String) async throws -> SessionFile {
        let lock = try await SessionFile.lock(path + ".lock")
        defer { lock.unlock() }
        let keyFile = path + ".key"
        if !FileManager.default.fileExists(atPath: keyFile) {
            try SessionFile.write(Data((0..<32).map { _ in UInt8.random(in: 0...255) }), to: keyFile)     // the system's secure generator
        }
        guard let key = FileManager.default.contents(atPath: keyFile), key.count == 32 else { throw OrdaError.usage("cannot read \(keyFile)") }
        let name = pbkdf2(password: Data(identity.utf8), salt: key, rounds: 20_000).prefix(16).map { hex($0, 2) }.joined()
        return SessionFile(path: "\(path).\(name)", lockPath: "\(path).lock\(name.first!)")
    }
}

/// One block (32 bytes) of PBKDF2-HMAC-SHA256.
func pbkdf2(password: Data, salt: Data, rounds: Int) -> [UInt8] {
    let key = SymmetricKey(data: password)
    var u = Array(HMAC<SHA256>.authenticationCode(for: salt + [0, 0, 0, 1], using: key))
    var out = u
    for _ in 1..<rounds {
        u = Array(HMAC<SHA256>.authenticationCode(for: u, using: key))
        for i in out.indices { out[i] ^= u[i] }
    }
    return out
}

struct SessionFile: Sendable {
    typealias Cookies = [String: String]
    let path, lockPath: String

    func load() -> Cookies {
        guard let data = FileManager.default.contents(atPath: path), case .object(let o)? = JSON(parsing: data) else { return [:] }
        return o.compactMapValues(\.string)
    }
    /// A failure here only costs a login next time.
    func save(_ cookies: Cookies) { try? Self.write(Data(JSON.object(cookies.mapValues(JSON.string)).description.utf8), to: path) }
    func clear() { try? FileManager.default.removeItem(atPath: path) }
    /// Held while logging in, so that one worker logs in and the others reuse its session.
    func lock() async throws -> Lock { try await Self.lock(lockPath) }

    struct Lock: Sendable {
        let fd: Int32
        func unlock() { close(fd) }
    }
    /// Waits without blocking a thread.
    static func lock(_ path: String) async throws -> Lock {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw OrdaError.usage("cannot use session files: \(path): \(String(cString: strerror(errno)))") }
        do {
            while flock(fd, LOCK_EX | LOCK_NB) != 0 { try await Task.sleep(nanoseconds: 15_000_000) }
        } catch {
            close(fd)
            throw error
        }
        return Lock(fd: fd)
    }
    static func write(_ data: Data, to path: String) throws {
        let tmp = "\(path).\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]), rename(tmp, path) == 0 else {
            unlink(tmp)
            throw OrdaError.usage("cannot write \(path)")
        }
    }
}
