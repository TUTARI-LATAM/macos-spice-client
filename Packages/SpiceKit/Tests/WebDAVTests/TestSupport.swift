import Foundation
import Testing
@testable import WebDAV

/// Temporary directory with automatic cleanup.
final class TempFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("spice-webdav-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    @discardableResult
    func write(_ relativePath: String, _ text: String) throws -> URL {
        try write(relativePath, Array(text.utf8))
    }

    @discardableResult
    func write(_ relativePath: String, _ bytes: [UInt8]) throws -> URL {
        let file = url.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(bytes).write(to: file)
        return file
    }

    func read(_ relativePath: String) throws -> [UInt8] {
        try [UInt8](Data(contentsOf: url.appendingPathComponent(relativePath)))
    }

    func exists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appendingPathComponent(relativePath).path)
    }

    func createDirectory(_ relativePath: String) throws {
        try FileManager.default.createDirectory(at: url.appendingPathComponent(relativePath),
                                                withIntermediateDirectories: true)
    }

    /// Creates a symlink at `relativePath` pointing at `destination`.
    func createSymlink(_ relativePath: String, to destination: String) throws {
        try FileManager.default.createSymbolicLink(
            atPath: url.appendingPathComponent(relativePath).path,
            withDestinationPath: destination
        )
    }

    func list() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
    }
}

struct ParsedResponse {
    let status: Int
    let headers: [String: String]
    let body: [UInt8]

    var bodyText: String { String(decoding: body, as: UTF8.self) }
}

/// Drives `WebDAVServerCore` with raw HTTP bytes and collects the response.
struct CoreHarness {
    let core: WebDAVServerCore
    var clientID: Int64 = 1

    init(core: WebDAVServerCore, clientID: Int64 = 1) {
        self.core = core
        self.clientID = clientID
    }

    /// Feeds bytes until the engine goes quiet. Returns all bytes and whether the
    /// guest connection ended (`.end`).
    func exchange(_ bytes: [UInt8]) async -> (data: [UInt8], ended: Bool) {
        var data: [UInt8] = []
        var outputs = await core.receive(clientID: clientID, bytes: bytes)
        var ended = false
        while true {
            for output in outputs {
                switch output {
                case .bytes(_, let chunk):
                    data.append(contentsOf: chunk)
                case .end:
                    ended = true
                }
            }
            if ended { break }
            outputs = await core.drain(clientID: clientID)
            if outputs.isEmpty { break }
        }
        return (data, ended)
    }

    func sendRaw(_ raw: String) async -> (data: [UInt8], ended: Bool) {
        await exchange(Array(raw.utf8))
    }

    func request(
        _ method: String,
        _ path: String,
        headers: [(String, String)] = [],
        body: [UInt8] = [],
        connection: String = "close"
    ) async -> ParsedResponse {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\n"
        if connection.isEmpty == false {
            head += "Connection: \(connection)\r\n"
        }
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Length: \(body.count)\r\n\r\n"
        var raw = Array(head.utf8)
        raw.append(contentsOf: body)
        let result = await exchange(raw)
        let parsedResponse = method == "HEAD"
            ? TestHTTPParser.parseResponseHead(result.data)
            : TestHTTPParser.parseResponse(result.data)
        guard let parsed = parsedResponse else {
            Issue.record("response did not parse: \(String(decoding: result.data.prefix(400), as: UTF8.self))")
            return ParsedResponse(status: 0, headers: [:], body: [])
        }
        return parsed
    }

    /// Sends a chunked request body with `Transfer-Encoding: chunked`.
    func chunkedRequest(
        _ method: String,
        _ path: String,
        chunks: [[UInt8]],
        headers: [(String, String)] = []
    ) async -> ParsedResponse {
        var raw = Array("\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n".utf8)
        for (name, value) in headers {
            raw.append(contentsOf: Array("\(name): \(value)\r\n".utf8))
        }
        raw.append(contentsOf: Array("Transfer-Encoding: chunked\r\n\r\n".utf8))
        for chunk in chunks {
            raw.append(contentsOf: Array(String(chunk.count, radix: 16).utf8))
            raw.append(contentsOf: [0x0D, 0x0A])
            raw.append(contentsOf: chunk)
            raw.append(contentsOf: [0x0D, 0x0A])
        }
        raw.append(contentsOf: Array("0\r\n\r\n".utf8))
        let result = await exchange(raw)
        let parsedResponse = method == "HEAD"
            ? TestHTTPParser.parseResponseHead(result.data)
            : TestHTTPParser.parseResponse(result.data)
        guard let parsed = parsedResponse else {
            Issue.record("chunked response did not parse")
            return ParsedResponse(status: 0, headers: [:], body: [])
        }
        return parsed
    }
}

enum TestHTTPParser {
    /// Parses one HTTP/1.x response. Returns `nil` for an incomplete response.
    static func parseResponse(_ bytes: [UInt8]) -> ParsedResponse? {
        guard let headerEnd = findHeaderEnd(bytes) else { return nil }
        let headBytes = Array(bytes[0 ..< headerEnd])
        let remaining = Array(bytes[(headerEnd + 4)...])
        guard let parsed = parseStatusAndHeaders(headBytes, body: []) else { return nil }
        let contentLength = Int(parsed.headers["content-length"] ?? "0") ?? 0
        guard remaining.count >= contentLength else { return nil }
        return ParsedResponse(status: parsed.status, headers: parsed.headers,
                              body: Array(remaining.prefix(contentLength)))
    }

    /// Parses status line + headers and ignores any (absent) body, for HEAD.
    static func parseResponseHead(_ bytes: [UInt8]) -> ParsedResponse? {
        guard let headerEnd = findHeaderEnd(bytes) else { return nil }
        return parseStatusAndHeaders(Array(bytes[0 ..< headerEnd]), body: [])
    }

    private static func parseStatusAndHeaders(_ headBytes: [UInt8], body: [UInt8]) -> ParsedResponse? {
        let lines = splitLines(headBytes)
        guard let statusLine = lines.first else { return nil }
        let fields = statusLine.split(separator: 0x20, omittingEmptySubsequences: true)
        guard fields.count >= 2 else { return nil }
        let version = String(decoding: fields[0], as: UTF8.self)
        guard version.hasPrefix("HTTP/1."),
              let status = Int(String(decoding: fields[1], as: UTF8.self))
        else {
            return nil
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: 0x3A) else { return nil }
            let name = String(decoding: line[0 ..< colon], as: UTF8.self).lowercased()
            var value = String(decoding: line[(colon + 1)...], as: UTF8.self)
            if value.hasPrefix(" ") { value.removeFirst() }
            headers[name] = value
        }
        return ParsedResponse(status: status, headers: headers, body: body)
    }

    static func findHeaderEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        var index = 0
        while index <= bytes.count - 4 {
            if bytes[index] == 0x0D, bytes[index + 1] == 0x0A,
               bytes[index + 2] == 0x0D, bytes[index + 3] == 0x0A
            {
                return index
            }
            index += 1
        }
        return nil
    }

    static func splitLines(_ bytes: [UInt8]) -> [[UInt8]] {
        var lines: [[UInt8]] = []
        var start = 0
        var index = 0
        while index + 1 < bytes.count {
            if bytes[index] == 0x0D, bytes[index + 1] == 0x0A {
                lines.append(Array(bytes[start ..< index]))
                index += 2
                start = index
            } else {
                index += 1
            }
        }
        if start < bytes.count { lines.append(Array(bytes[start...])) }
        return lines
    }
}

/// Creates a read-only engine over `folder`.
func makeEngine(folder: TempFolder, policy: SharedFolderPolicy = .readOnly) -> WebDAVServerCore {
    WebDAVServerCore(root: folder.url, policy: policy)
}

/// Builds `Content-Length`-framed PUT bytes for tests that need the exact wire form.
func putRequestBytes(
    _ path: String,
    body: [UInt8],
    extraHeaders: [(String, String)] = [],
    connection: String = "close"
) -> [UInt8] {
    var raw = Array("PUT \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: \(connection)\r\n".utf8)
    for (name, value) in extraHeaders {
        raw.append(contentsOf: Array("\(name): \(value)\r\n".utf8))
    }
    raw.append(contentsOf: Array("Content-Length: \(body.count)\r\n\r\n".utf8))
    raw.append(contentsOf: body)
    return raw
}
