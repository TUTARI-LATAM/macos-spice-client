import Foundation

/// Ordered, case-insensitive HTTP header collection.
///
/// The request parser validates names/values before storing them; response
/// construction goes through `sanitizedValue` so no generated or filesystem
/// derived value can inject a CR/LF into the serialized head.
public struct HTTPHeaders: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    private var fields: [Field] = []

    public init() {}

    public init(_ fields: [Field]) {
        self.fields = fields
    }

    public var count: Int { fields.count }
    public var all: [Field] { fields }
    public var isEmpty: Bool { fields.isEmpty }

    public mutating func append(name: String, value: String) {
        fields.append(Field(name: name, value: value))
    }

    public mutating func append(_ field: Field) {
        fields.append(field)
    }

    /// First value for `name`, compared case-insensitively.
    public func first(_ name: String) -> String? {
        fields.first { $0.name.lowercased() == name.lowercased() }?.value
    }

    public func allValues(_ name: String) -> [String] {
        fields.filter { $0.name.lowercased() == name.lowercased() }.map(\.value)
    }

    public func contains(_ name: String) -> Bool {
        fields.contains { $0.name.lowercased() == name.lowercased() }
    }

    /// Serializes the field lines (no status line, no terminating CRLFCRLF).
    /// Field order is preserved; names and values are sanitized.
    func serializedLines() -> [UInt8] {
        var bytes: [UInt8] = []
        for field in fields {
            guard HTTPTokens.isValid(field.name) else { continue }
            let value = HTTPHeaderValue.sanitize(field.value)
            bytes.append(contentsOf: field.name.utf8)
            bytes.append(contentsOf: [0x3A, 0x20])  // ": "
            bytes.append(contentsOf: value.utf8)
            bytes.append(contentsOf: [0x0D, 0x0A])
        }
        return bytes
    }
}

/// RFC 7230 token validation and header value sanitization.
public enum HTTPTokens {
    /// `tchar` per RFC 7230 §3.2.6: `!#$%&'*+-.^_`|~` plus alphanumerics.
    public static func isValid(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        for byte in token.utf8 where !isTokenByte(byte) { return false }
        return true
    }

    @inline(__always)
    static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A, 0x2B, 0x2D, 0x2E,
             0x5E, 0x5F, 0x60, 0x7C, 0x7E:
            return true
        case 0x30 ... 0x39, 0x41 ... 0x5A, 0x61 ... 0x7A:
            return true
        default:
            return false
        }
    }
}

/// Header-value validation (requests) and sanitization (responses).
public enum HTTPHeaderValue {
    /// Request values: printable ASCII plus HTAB (obs-text is rejected; no guest
    /// client needs it and accepting high bytes widens log/format-injection
    /// surface). Leading/trailing OWS is trimmed by the parser.
    public static func isValidRequestValue(_ value: String) -> Bool {
        for byte in value.utf8 {
            switch byte {
            case 0x09, 0x20 ... 0x7E:
                continue
            default:
                return false
            }
        }
        return true
    }

    /// Response values: strips CR, LF, NUL and other controls (replaced with a
    /// space) and bounds the length. Generated values should never trip this;
    /// it is the last line of defence against header injection.
    public static func sanitize(_ value: String) -> String {
        var output = String()
        output.reserveCapacity(min(value.count, 256))
        for scalar in value.unicodeScalars {
            if output.utf8.count >= maxResponseValueBytes { break }
            switch scalar.value {
            case 0x09, 0x20 ... 0x7E:
                output.unicodeScalars.append(scalar)
            case 0x80 ... 0x10FFFF:
                // Non-ASCII is legal obs-text but we only generate ASCII values;
                // percent/XML encode anything that needs bytes beyond ASCII.
                output.unicodeScalars.append(" ")
            default:
                output.unicodeScalars.append(" ")
            }
        }
        return output
    }

    /// Bound for one serialized response header value.
    public static let maxResponseValueBytes = 8 * 1024
}
