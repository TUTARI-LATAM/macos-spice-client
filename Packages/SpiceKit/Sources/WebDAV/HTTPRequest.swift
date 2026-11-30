import Foundation

/// HTTP protocol version accepted on the wire.
public enum HTTPVersion: Sendable, Equatable {
    case http10
    case http11
}

/// Methods the engine knows. Unrecognized *valid* tokens are accepted by the
/// parser (they are answered with 405, not a parse error).
public enum HTTPMethod: String, Sendable, CaseIterable {
    case options = "OPTIONS"
    case get = "GET"
    case head = "HEAD"
    case put = "PUT"
    case delete = "DELETE"
    case mkcol = "MKCOL"
    case copy = "COPY"
    case move = "MOVE"
    case lock = "LOCK"
    case unlock = "UNLOCK"
    case propfind = "PROPFIND"
    case proppatch = "PROPPATCH"
}

/// Parser/connection bounds. All are hard caps: no allocation is driven by a
/// wire-declared size beyond these.
public struct HTTPLimits: Sendable, Equatable {
    /// Longest request line accepted.
    public var maxRequestLineBytes = 8 * 1024
    /// Request line + all headers, excluding the terminating CRLFCRLF.
    public var maxHeadBytes = 16 * 1024
    /// Maximum number of header fields.
    public var maxHeaderCount = 64
    /// Maximum length of one header value.
    public var maxHeaderValueBytes = 8 * 1024
    /// Absolute cap on a request body, independent of the per-session quota.
    public var maxBodyBytes = 1024 * 1024 * 1024
    /// Maximum length of a chunk-size line (including extensions) or a trailer line.
    public var maxChunkLineBytes = 1024
    /// Total trailer bytes accepted after the final chunk.
    public var maxTrailerBytes = 8 * 1024
    /// Maximum bytes a connection may buffer while waiting for a response to drain.
    public var maxInputBufferBytes = 64 * 1024

    public init() {}

    public static let `default` = HTTPLimits()
}

/// A parsed request head. The body follows on the wire according to
/// `bodyFraming`; `HTTPConnection` decodes it.
public struct HTTPRequest: Sendable, Equatable {
    /// `nil` for a syntactically valid but unknown method (answered 405).
    public let method: HTTPMethod?
    public let rawMethod: String
    /// Raw request-target exactly as received (validation/percent-decoding is a
    /// separate, later step so parser tests stay independent of the filesystem).
    public let target: String
    public let version: HTTPVersion
    public let headers: HTTPHeaders
    public let bodyFraming: HTTPBodyFraming
    /// Keep-alive after this request: HTTP/1.1 default unless `Connection: close`,
    /// HTTP/1.0 only with `Connection: keep-alive`.
    public let keepAlive: Bool
    /// `Expect: 100-continue`.
    public let expectsContinue: Bool

    public var isHEAD: Bool { method == .head }

    public init(
        method: HTTPMethod?,
        rawMethod: String,
        target: String,
        version: HTTPVersion,
        headers: HTTPHeaders,
        bodyFraming: HTTPBodyFraming,
        keepAlive: Bool,
        expectsContinue: Bool
    ) {
        self.method = method
        self.rawMethod = rawMethod
        self.target = target
        self.version = version
        self.headers = headers
        self.bodyFraming = bodyFraming
        self.keepAlive = keepAlive
        self.expectsContinue = expectsContinue
    }
}

public enum HTTPRequestParseOutcome: Sendable, Equatable {
    case incomplete
    case complete(HTTPRequest, consumedBytes: Int)
}

public enum HTTPRequestParseError: Error, Equatable, Sendable {
    case requestLineTooLong
    case headTooLarge
    case tooManyHeaders
    case headerValueTooLarge
    case malformedRequestLine
    case invalidMethod
    case invalidTarget
    case unsupportedVersion
    case malformedHeader
    case obsFold
    case duplicateHost
    case missingHost
    case invalidContentLength(String)
    case contentLengthTooLarge(Int)
    case conflictingFraming
    case unsupportedTransferEncoding(String)
    case invalidExpectation(String)
}

/// Strict HTTP/1.1 request-head parser (RFC 7230 §3).
///
/// Deliberately conservative: CRLF only (no bare LF), no obs-fold, no duplicate
/// `Content-Length` (even identical), no `Content-Length` + `Transfer-Encoding`
/// combination, only `Transfer-Encoding: chunked`, no obs-text in header values.
public enum HTTPRequestParser {
    private static let crlf: [UInt8] = [0x0D, 0x0A]

    public static func parse(
        _ buffer: [UInt8],
        limits: HTTPLimits = .default
    ) throws(HTTPRequestParseError) -> HTTPRequestParseOutcome {
        guard let end = findHeadTerminator(buffer) else {
            // Incomplete, but reject a stream that is already over the cap rather
            // than buffering it.
            if buffer.count > limits.maxHeadBytes {
                throw .headTooLarge
            }
            if findFirst(buffer, crlf, upTo: min(buffer.count, limits.maxRequestLineBytes + 1)) == nil,
               buffer.count > limits.maxRequestLineBytes
            {
                throw .requestLineTooLong
            }
            return .incomplete
        }
        guard end <= limits.maxHeadBytes else { throw .headTooLarge }

        let head = Array(buffer[0 ..< end])
        try validateCRLFOnly(head, includesTerminator: true)

        let lines = splitLines(head)
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            throw .malformedRequestLine
        }
        guard requestLine.count <= limits.maxRequestLineBytes else { throw .requestLineTooLong }

        let requestLineFields = splitOnSpaces(requestLine)
        guard requestLineFields.count == 3 else { throw .malformedRequestLine }
        let methodBytes = requestLineFields[0]
        let targetBytes = requestLineFields[1]
        let versionBytes = requestLineFields[2]

        guard !methodBytes.isEmpty, HTTPTokens.isValid(String(decoding: methodBytes, as: UTF8.self)) else {
            throw .invalidMethod
        }
        let rawMethod = String(decoding: methodBytes, as: UTF8.self)

        guard let target = String(bytes: targetBytes, encoding: .utf8), isValidTarget(target) else {
            throw .invalidTarget
        }
        let version: HTTPVersion
        switch String(decoding: versionBytes, as: UTF8.self) {
        case "HTTP/1.1": version = .http11
        case "HTTP/1.0": version = .http10
        case let other where other.hasPrefix("HTTP/"): throw .unsupportedVersion
        default: throw .malformedRequestLine
        }

        guard lines.count - 1 <= limits.maxHeaderCount else { throw .tooManyHeaders }
        var headers = HTTPHeaders()
        for line in lines.dropFirst() {
            guard !line.isEmpty else { throw .malformedHeader }
            guard line.first != 0x20, line.first != 0x09 else { throw .obsFold }
            guard let colon = line.firstIndex(of: 0x3A) else { throw .malformedHeader }
            let nameBytes = Array(line[0 ..< colon])
            let name = String(decoding: nameBytes, as: UTF8.self)
            guard HTTPTokens.isValid(name) else { throw .malformedHeader }
            var valueBytes = Array(line[(colon + 1)...])
            trimOWS(&valueBytes)
            guard valueBytes.count <= limits.maxHeaderValueBytes else { throw .headerValueTooLarge }
            let value = String(decoding: valueBytes, as: UTF8.self)
            guard HTTPHeaderValue.isValidRequestValue(value) else { throw .malformedHeader }
            headers.append(name: name, value: value)
        }

        // Host rules close the classic request-smuggling / virtual-host ambiguity.
        let hosts = headers.allValues("Host")
        if version == .http11 {
            if hosts.isEmpty { throw .missingHost }
            if hosts.count > 1 { throw .duplicateHost }
        } else if hosts.count > 1 {
            throw .duplicateHost
        }

        // Framing: reject every ambiguous or unsupported combination.
        let transferEncodingValues = headers.allValues("Transfer-Encoding")
        let contentLengths = headers.allValues("Content-Length")
        if !transferEncodingValues.isEmpty && !contentLengths.isEmpty {
            throw .conflictingFraming
        }
        let framing: HTTPBodyFraming
        if !transferEncodingValues.isEmpty {
            // A `Transfer-Encoding` field that yields no token (`Transfer-Encoding:`
            // with an empty/whitespace value, or `a,,b`) is invalid. Treating it as
            // "no encoding" would select a different body framing than a peer that
            // rejects the field and is the classic request-smuggling shape, so it is
            // an error rather than a silent fallback. Only one `chunked` coding is
            // accepted (RFC 7230 §3.3.3).
            let tokens = strictCommaTokens(transferEncodingValues)
            guard let tokens, tokens.map({ $0.lowercased() }) == ["chunked"] else {
                throw .unsupportedTransferEncoding(
                    tokens?.joined(separator: ",")
                        ?? transferEncodingValues.joined(separator: ","))
            }
            framing = .chunked
        } else if !contentLengths.isEmpty {
            guard contentLengths.count == 1 else {
                throw .invalidContentLength(contentLengths.joined(separator: ","))
            }
            let text = contentLengths[0]
            guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
                throw .invalidContentLength(text)
            }
            guard let length = Int(text), length <= limits.maxBodyBytes else {
                throw .contentLengthTooLarge(Int(text.prefix(19)) ?? Int.max)
            }
            framing = length == 0 ? .none : .contentLength(length)
        } else {
            framing = .none
        }

        let expectValues = headers.allValues("Expect")
        for value in expectValues {
            let expectations = commaTokens([value]).map { $0.lowercased() }
            guard expectations == ["100-continue"] else {
                throw .invalidExpectation(value)
            }
        }

        let connectionTokens = commaTokens(headers.allValues("Connection")).map { $0.lowercased() }
        let keepAlive: Bool
        switch version {
        case .http11: keepAlive = !connectionTokens.contains("close")
        case .http10: keepAlive = connectionTokens.contains("keep-alive")
        }

        let request = HTTPRequest(
            method: HTTPMethod(rawValue: rawMethod),
            rawMethod: rawMethod,
            target: target,
            version: version,
            headers: headers,
            bodyFraming: framing,
            keepAlive: keepAlive,
            expectsContinue: headers.contains("Expect")
        )
        return .complete(request, consumedBytes: end + 4)
    }

    // MARK: - Framing-independent helpers

    private static func findHeadTerminator(_ buffer: [UInt8]) -> Int? {
        guard buffer.count >= 4 else { return nil }
        var index = 0
        while index <= buffer.count - 4 {
            if buffer[index] == 0x0D, buffer[index + 1] == 0x0A,
               buffer[index + 2] == 0x0D, buffer[index + 3] == 0x0A
            {
                return index
            }
            index += 1
        }
        return nil
    }

    /// Rejects bare LF, bare CR and NUL outside the allowed structure. The body
    /// separator is allowed at the very end (`includesTerminator`).
    private static func validateCRLFOnly(_ bytes: [UInt8], includesTerminator: Bool) throws(HTTPRequestParseError) {
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 0x0D {
                guard index + 1 < bytes.count, bytes[index + 1] == 0x0A else { throw .malformedRequestLine }
                index += 2
                continue
            }
            if byte == 0x0A { throw .malformedRequestLine }
            if byte == 0x00 { throw .malformedRequestLine }
            index += 1
        }
        if includesTerminator, !bytes.isEmpty { return }  // last pair validated by the loop
    }

    private static func splitLines(_ head: [UInt8]) -> [[UInt8]] {
        var lines: [[UInt8]] = []
        var lineStart = 0
        var index = 0
        while index + 1 < head.count {
            if head[index] == 0x0D, head[index + 1] == 0x0A {
                lines.append(Array(head[lineStart ..< index]))
                index += 2
                lineStart = index
            } else {
                index += 1
            }
        }
        if lineStart < head.count {
            lines.append(Array(head[lineStart...]))
        }
        return lines
    }

    private static func splitOnSpaces(_ line: [UInt8]) -> [[UInt8]] {
        var parts: [[UInt8]] = []
        var current: [UInt8] = []
        for byte in line {
            if byte == 0x20 {
                if current.isEmpty { return [] }  // double space / leading space
                parts.append(current)
                current = []
            } else {
                current.append(byte)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    private static func isValidTarget(_ target: String) -> Bool {
        guard !target.isEmpty else { return false }
        for byte in target.utf8 {
            switch byte {
            case 0x21 ... 0x7E where byte != 0x23:  // no fragment '#'
                continue
            default:
                return false
            }
        }
        return true
    }

    private static func trimOWS(_ bytes: inout [UInt8]) {
        while let first = bytes.first, first == 0x20 || first == 0x09 { bytes.removeFirst() }
        while let last = bytes.last, last == 0x20 || last == 0x09 { bytes.removeLast() }
    }

    private static func commaTokens(_ values: [String]) -> [String] {
        var tokens: [String] = []
        for value in values {
            for part in value.split(separator: ",", omittingEmptySubsequences: true) {
                let token = part.trimmingCharacters(in: .whitespaces)
                if !token.isEmpty { tokens.append(token) }
            }
        }
        return tokens
    }

    /// Like `commaTokens`, but `nil` when any list element is empty. Used for
    /// framing-relevant fields where an empty element must not be silently dropped.
    private static func strictCommaTokens(_ values: [String]) -> [String]? {
        var tokens: [String] = []
        for value in values {
            for part in value.split(separator: ",", omittingEmptySubsequences: false) {
                let token = part.trimmingCharacters(in: .whitespaces)
                guard !token.isEmpty else { return nil }
                tokens.append(token)
            }
        }
        return tokens
    }

    private static func findFirst(_ haystack: [UInt8], _ needle: [UInt8], upTo limit: Int) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let maxIndex = min(limit, haystack.count) - needle.count
        guard maxIndex >= 0 else { return nil }
        for index in 0 ... maxIndex where haystack[index] == needle[0] {
            var matched = true
            for offset in 1 ..< needle.count where haystack[index + offset] != needle[offset] {
                matched = false
                break
            }
            if matched { return index }
        }
        return nil
    }
}
