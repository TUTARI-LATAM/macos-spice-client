import Foundation

/// A single byte range from a `Range: bytes=` request header.
struct HTTPRange: Sendable, Equatable {
    let offset: Int64
    let length: Int64
    var end: Int64 { offset + length - 1 }
}

enum HTTPRangeResolution: Sendable, Equatable {
    /// Serve the whole representation (no Range header, or an unsupported one).
    case full
    /// Serve `range` out of a representation of `totalSize` bytes (206).
    case partial(HTTPRange, totalSize: Int64)
    /// Range is syntactically valid but unsatisfiable (416).
    case unsatisfiable
}

enum HTTPRangeParser {
    /// Parses a single `bytes=` range. Multiple ranges and other units are
    /// ignored (full response), which RFC 7233 permits; invalid syntax is also
    /// ignored. Only a syntactically valid but unsatisfiable range yields 416.
    static func resolve(header: String, totalSize: Int64) -> HTTPRangeResolution {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return .full }
        let specification = trimmed.dropFirst("bytes=".count)
        guard !specification.contains(",") else { return .full }
        let parts = specification.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return .full }
        let startText = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endText = String(parts[1]).trimmingCharacters(in: .whitespaces)
        guard totalSize >= 0 else { return .full }

        if startText.isEmpty {
            // suffix-byte-range-spec: the last N bytes.
            guard let suffix = Int64(endText), suffix > 0 else { return .full }
            guard totalSize > 0 else { return .unsatisfiable }
            let length = min(suffix, totalSize)
            return .partial(HTTPRange(offset: totalSize - length, length: length), totalSize: totalSize)
        }
        guard let start = Int64(startText), start >= 0 else { return .full }
        guard totalSize > 0, start < totalSize else { return .unsatisfiable }
        let end: Int64
        if endText.isEmpty {
            end = totalSize - 1
        } else {
            guard let parsed = Int64(endText), parsed >= start else { return .full }
            end = min(parsed, totalSize - 1)
        }
        return .partial(HTTPRange(offset: start, length: end - start + 1), totalSize: totalSize)
    }
}
