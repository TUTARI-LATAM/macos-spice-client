import Foundation

/// HTTP status codes the engine can emit. Only RFC-defined codes are listed.
public enum HTTPStatus: UInt16, Sendable, Equatable, CaseIterable {
    case `continue` = 100
    case ok = 200
    case created = 201
    case noContent = 204
    case partialContent = 206
    case multiStatus = 207
    case badRequest = 400
    case forbidden = 403
    case notFound = 404
    case methodNotAllowed = 405
    case requestTimeout = 408
    case conflict = 409
    case lengthRequired = 411
    case payloadTooLarge = 413
    case uriTooLong = 414
    case unsupportedMediaType = 415
    case rangeNotSatisfiable = 416
    case expectationFailed = 417
    case preconditionFailed = 412
    case requestHeaderFieldsTooLarge = 431
    case internalServerError = 500
    case notImplemented = 501
    case serviceUnavailable = 503
    case insufficientStorage = 507
    case httpVersionNotSupported = 505

    public var reasonPhrase: String {
        switch self {
        case .continue: "Continue"
        case .ok: "OK"
        case .created: "Created"
        case .noContent: "No Content"
        case .partialContent: "Partial Content"
        case .multiStatus: "Multi-Status"
        case .badRequest: "Bad Request"
        case .forbidden: "Forbidden"
        case .notFound: "Not Found"
        case .methodNotAllowed: "Method Not Allowed"
        case .requestTimeout: "Request Timeout"
        case .conflict: "Conflict"
        case .lengthRequired: "Length Required"
        case .payloadTooLarge: "Payload Too Large"
        case .uriTooLong: "URI Too Long"
        case .unsupportedMediaType: "Unsupported Media Type"
        case .rangeNotSatisfiable: "Range Not Satisfiable"
        case .expectationFailed: "Expectation Failed"
        case .preconditionFailed: "Precondition Failed"
        case .requestHeaderFieldsTooLarge: "Request Header Fields Too Large"
        case .internalServerError: "Internal Server Error"
        case .notImplemented: "Not Implemented"
        case .serviceUnavailable: "Service Unavailable"
        case .insufficientStorage: "Insufficient Storage"
        case .httpVersionNotSupported: "HTTP Version Not Supported"
        }
    }

    /// 1xx/204/304 never carry a body or Content-Length (RFC 7230 §3.3).
    public var allowsResponseBody: Bool {
        switch self {
        case .continue, .noContent:
            return false
        default:
            return true
        }
    }
}

/// Request body framing selected by the parser. Never both: ambiguous framing is
/// rejected as a request-smuggling defence.
public enum HTTPBodyFraming: Sendable, Equatable {
    case none
    case contentLength(Int)
    case chunked

    public var isChunked: Bool {
        if case .chunked = self { return true }
        return false
    }

    public var contentLength: Int? {
        if case .contentLength(let length) = self { return length }
        return nil
    }
}

/// Streaming response body. The engine uses a file-backed stream; tests can use
/// `BytesStream`. The connection pulls chunks lazily so a large GET never has to
/// be materialized in memory.
public protocol HTTPBodyStream: AnyObject {
    var contentLength: Int { get }
    /// Returns the next chunk (at most `maxBytes`), or `nil` at EOF. Throwing
    /// aborts the HTTP connection: a short body must not be presented as success.
    func read(maxBytes: Int) throws -> [UInt8]?
    /// Releases the underlying resource. Idempotent.
    func close()
}

public enum HTTPResponseBody {
    case empty
    case bytes([UInt8])
    case stream(any HTTPBodyStream)

    public var contentLength: Int {
        switch self {
        case .empty: 0
        case .bytes(let bytes): bytes.count
        case .stream(let stream): stream.contentLength
        }
    }
}

extension HTTPResponseBody {
    func closeIfStream() {
        if case .stream(let stream) = self { stream.close() }
    }
}

/// In-memory body stream used for generated bodies (multistatus XML, errors).
final class ByteArrayStream: HTTPBodyStream {
    private var bytes: [UInt8]
    private var offset = 0
    private var closed = false

    var contentLength: Int { bytes.count }

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    func read(maxBytes: Int) -> [UInt8]? {
        guard !closed, offset < bytes.count else { return nil }
        let end = min(offset + max(1, maxBytes), bytes.count)
        let chunk = Array(bytes[offset ..< end])
        offset = end
        return chunk
    }

    func close() {
        closed = true
        bytes.removeAll(keepingCapacity: false)
    }
}

/// A complete HTTP response. Serialization always produces a sized body (no
/// chunked response framing): every body has a known Content-Length.
public struct HTTPResponse {
    public var status: HTTPStatus
    public var headers: HTTPHeaders
    public var body: HTTPResponseBody
    /// Force `Connection: close` after this response (used for 400/413/507 and
    /// any response after which the request stream cannot be trusted).
    public var closeConnection: Bool

    public init(
        status: HTTPStatus,
        headers: HTTPHeaders = HTTPHeaders(),
        body: HTTPResponseBody = .empty,
        closeConnection: Bool = false
    ) {
        self.status = status
        self.headers = headers
        self.body = body
        self.closeConnection = closeConnection
    }

    /// Convenience for empty-body statuses.
    public init(status: HTTPStatus, closeConnection: Bool = false) {
        self.init(status: status, body: .empty, closeConnection: closeConnection)
    }

    /// Convenience for small text/XML bodies.
    public static func bytes(
        _ status: HTTPStatus,
        contentType: String,
        body: [UInt8],
        closeConnection: Bool = false
    ) -> HTTPResponse {
        var headers = HTTPHeaders()
        headers.append(name: "Content-Type", value: contentType)
        return HTTPResponse(status: status, headers: headers, body: .bytes(body),
                            closeConnection: closeConnection)
    }

    /// Serializes the status line and headers. Callers then write the body
    /// (unless the response status forbids it, or the request was HEAD).
    ///
    /// `Content-Length` and `Connection` are generated here, never taken from
    /// `headers`, so a caller cannot emit a conflicting duplicate.
    func serializedHead(httpVersion: HTTPVersion, close: Bool) -> [UInt8] {
        var fields = headers.all.filter {
            let name = $0.name.lowercased()
            return name != "content-length" && name != "connection"
        }
        if !fields.contains(where: { $0.name.lowercased() == "date" }) {
            fields.insert(HTTPHeaders.Field(name: "Date", value: HTTPDate.rfc1123(Date())), at: 0)
        }
        if !fields.contains(where: { $0.name.lowercased() == "server" }) {
            fields.insert(HTTPHeaders.Field(name: "Server", value: "SpiceClient"),
                          at: fields.startIndex)
        }
        if status.allowsResponseBody {
            fields.append(HTTPHeaders.Field(name: "Content-Length", value: String(body.contentLength)))
        }
        if close {
            fields.append(HTTPHeaders.Field(name: "Connection", value: "close"))
        } else if httpVersion == .http10 {
            fields.append(HTTPHeaders.Field(name: "Connection", value: "keep-alive"))
        }

        var bytes: [UInt8] = []
        bytes.append(contentsOf: "HTTP/1.1 \(status.rawValue) \(status.reasonPhrase)\r\n".utf8)
        bytes.append(contentsOf: HTTPHeaders(fields).serializedLines())
        bytes.append(contentsOf: [0x0D, 0x0A])
        return bytes
    }

    func closeBodyStream() {
        if case .stream(let stream) = body {
            stream.close()
        }
    }
}
