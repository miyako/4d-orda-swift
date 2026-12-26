public struct OrdaError: Error, Sendable, CustomStringConvertible {
    public enum Kind: Sendable {
        /// The call was wrong; nothing was sent.
        case usage
        /// No usable response. A write may or may not have been applied.
        case network
        /// 4D reported a failure that has no kind of its own.
        case server
        /// 401: guest session, expired session, or missing privilege.
        case auth
        /// 402: no free session or licence on the server.
        case noLicense
        /// Someone else saved the entity first (optimistic lock).
        case stale
        /// The entity is locked by another session or process.
        case locked
    }
    /// One entry of 4D's `__ERROR` list.
    public struct ServerMessage: Sendable, Equatable {
        public let message, component: String
        public let code: Int64
    }

    public let kind: Kind
    public let message: String
    public var httpStatus: Int?
    public var errors: [ServerMessage] = []
    /// The decoded response, if there was one.
    public var payload: JSON?
    public var description: String { "\(kind) error: \(message)" + (httpStatus.map { " (HTTP \($0))" } ?? "") }

    static func usage(_ message: String) -> OrdaError { OrdaError(kind: .usage, message: message) }

    /// Report a failure held in a response. An HTTP 200 can still carry `__ERROR`.
    static func check(_ status: Int, _ body: JSON) throws {
        let http: Kind = status == 401 ? .auth : status == 402 ? .noLicense : .server
        for item in body.array ?? [body] + (body["__ENTITIES"]?.array ?? []) {
            let errors = (item["__ERROR"]?.array ?? []).map {
                ServerMessage(message: $0["message"]?.string ?? "", component: $0["componentSignature"]?.string ?? "", code: $0["errCode"]?.int ?? 0)
            }
            let st = item["__STATUS"], code = st?["status"]?.int
            if errors.isEmpty && (st?["success"]?.bool ?? (st?["status"] == nil)) { continue }
            let kind: Kind = code == 2 || errors.contains { $0.code == 1263 } ? .stale : code == 3 ? .locked : http
            let message = errors.map(\.message).joined(separator: "; ")
            throw OrdaError(kind: kind, message: message.isEmpty ? st?["statusText"]?.string ?? "4D error" : message, httpStatus: status, errors: errors, payload: body)
        }
        if status != 200 { throw OrdaError(kind: http, message: "request refused", httpStatus: status, payload: body) }
    }
}
