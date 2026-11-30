import Foundation

/// A validated WebDAV resource path: decoded path segments relative to the
/// shared root. No filesystem access happens here; `SharedDirectory` resolves
/// the segments with `openat`/`O_NOFOLLOW`.
///
/// Request targets and `Destination` headers are untrusted guest input. This is
/// the only place that percent-decodes them, exactly once, and it rejects every
/// way a decoding bug could turn a component into a separator or traversal:
/// encoded `/`, `\`, NUL, control bytes, `.`/`..`, empty (double-slash)
/// components, over-long names and over-deep paths.
struct WebDAVPath: Sendable, Equatable {
    /// Decoded path components; empty for the root.
    let components: [String]
    /// The target ended with `/` (a collection hint; file GET still works).
    let trailingSlash: Bool

    var isRoot: Bool { components.isEmpty }

    /// Decoded path length in UTF-8 bytes (for the policy path cap).
    var utf8Length: Int {
        components.reduce(0) { $0 + $1.utf8.count + 1 }
    }

    init(components: [String], trailingSlash: Bool) {
        self.components = components
        self.trailingSlash = trailingSlash
    }

    /// Parses a request-target (`origin-form` or `absolute-form`). Returns `nil`
    /// for anything malformed; the caller answers 400.
    static func requestPath(from target: String) -> WebDAVPath? {
        if target == "*" { return nil }  // caller handles `OPTIONS *`
        if target.hasPrefix("/") { return path(fromOriginForm: target) }
        // absolute-form is legal on the wire (RFC 7230 §5.3.2), even though the
        // in-process client normally uses origin-form.
        guard let schemeEnd = target.range(of: "://"),
              ["http", "https"].contains(target[..<schemeEnd.lowerBound].lowercased())
        else {
            return nil
        }
        let afterScheme = target[schemeEnd.upperBound...]
        guard let slash = afterScheme.firstIndex(of: "/") else {
            return WebDAVPath(components: [], trailingSlash: true)
        }
        return path(fromOriginForm: String(afterScheme[slash...]))
    }

    /// Parses a `Destination` header. RFC 4918 §10.3 requires class-1 clients to
    /// send an absolute URI (`http://host/path`); gvfs and the Windows WebClient do.
    /// An origin-form path is accepted too. The authority is deliberately ignored:
    /// this server is in-process per SPICE client with no listening socket, so no
    /// cross-server or cross-origin operation is possible and only the path under
    /// the shared root matters. Non-HTTP schemes and traversal are still rejected.
    static func destinationPath(from header: String) -> WebDAVPath? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        return requestPath(from: trimmed)
    }

    /// Absolute path string for a child entry, used by PROPFIND hrefs.
    func appending(_ name: String, isDirectory: Bool) -> WebDAVPath {
        WebDAVPath(components: components + [name], trailingSlash: isDirectory)
    }

    /// Percent-encoded href (RFC 3986 path segment encoding, UTF-8).
    var href: String {
        if components.isEmpty { return "/" }
        var result = "/"
        result += components.map(Self.percentEncodeSegment).joined(separator: "/")
        if trailingSlash { result += "/" }
        return result
    }

    // MARK: - Parsing

    private static func path(fromOriginForm raw: String) -> WebDAVPath? {
        var rawPath = raw
        if let query = rawPath.firstIndex(of: "?") {
            rawPath = String(rawPath[..<query])
        }
        guard rawPath.hasPrefix("/") else { return nil }
        let body = rawPath.dropFirst()
        var trailingSlash = body.hasSuffix("/")
        if body.isEmpty { trailingSlash = true }
        let rawComponents = body.split(separator: "/", omittingEmptySubsequences: false)
        var components: [String] = []
        for (index, rawComponent) in rawComponents.enumerated() {
            let isLast = index == rawComponents.count - 1
            if rawComponent.isEmpty {
                // A single trailing slash is fine; anywhere else it is a
                // double-slash path and rejected rather than normalized.
                if isLast && trailingSlash { continue }
                return nil
            }
            guard let decoded = percentDecode(Data(rawComponent.utf8)) else { return nil }
            guard let name = String(data: decoded, encoding: .utf8) else { return nil }
            guard validateComponent(name) else { return nil }
            components.append(name)
        }
        guard components.count <= WebDAVLimit.maxDepth else { return nil }
        let path = WebDAVPath(components: components, trailingSlash: trailingSlash)
        guard path.utf8Length <= WebDAVLimit.maxPathBytes else { return nil }
        return path
    }

    private static func validateComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        guard name.utf8.count <= WebDAVLimit.maxNameBytes else { return false }
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x00, 0x2F, 0x5C:  // NUL, '/', '\'
                return false
            case 0x01 ... 0x1F, 0x7F:
                return false
            default:
                continue
            }
        }
        return true
    }

    /// Percent-decodes exactly once. A decoded `/` or `\` is rejected in
    /// `validateComponent`, so `%2e%2e`, `..%2f`, `..%5c` and double encodings
    /// cannot become separators or traversal.
    private static func percentDecode(_ data: Data) -> Data? {
        var output = Data()
        output.reserveCapacity(data.count)
        var index = data.startIndex
        while index < data.endIndex {
            let byte = data[index]
            if byte == 0x25 {  // '%'
                guard index + 2 < data.endIndex,
                      let high = hexValue(data[index + 1]),
                      let low = hexValue(data[index + 2])
                else {
                    return nil
                }
                output.append(high << 4 | low)
                index += 3
            } else {
                output.append(byte)
                index += 1
            }
        }
        return output
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30 ... 0x39: byte - 0x30
        case 0x41 ... 0x46: byte - 0x41 + 10
        case 0x61 ... 0x66: byte - 0x61 + 10
        default: nil
        }
    }

    private static func percentEncodeSegment(_ segment: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in segment.utf8 {
            switch byte {
            case 0x41 ... 0x5A, 0x61 ... 0x7A, 0x30 ... 0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                result.append(byte)
            default:
                result.append(0x25)
                result.append(hex[Int(byte >> 4)])
                result.append(hex[Int(byte & 0x0F)])
            }
        }
        return String(decoding: result, as: UTF8.self)
    }
}
