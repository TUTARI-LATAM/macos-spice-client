import Foundation

/// An RFB protocol version (`RFB xxx.yyy\n`).
///
/// RFB versions are compared numerically; the client negotiates the highest version
/// it implements that is not higher than the server's. Only 3.3, 3.7 and 3.8 are
/// published (3.5 is treated as 3.3, matching common implementations).
public struct RFBProtocolVersion: Sendable, Equatable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int

    public init(major: Int, minor: Int) {
        self.major = major
        self.minor = minor
    }

    public static let v3_3 = RFBProtocolVersion(major: 3, minor: 3)
    public static let v3_7 = RFBProtocolVersion(major: 3, minor: 7)
    public static let v3_8 = RFBProtocolVersion(major: 3, minor: 8)

    /// Versions this client can speak, highest first.
    public static let supported: [RFBProtocolVersion] = [.v3_8, .v3_7, .v3_3]

    public var description: String { "RFB \(major).\(minor)" }

    /// The 12-byte `ProtocolVersion` wire representation.
    public var wireString: String {
        "RFB \(Self.padded(major)).\(Self.padded(minor))\n"
    }

    public var wireData: Data { Data(wireString.utf8) }

    public static func < (lhs: RFBProtocolVersion, rhs: RFBProtocolVersion) -> Bool {
        lhs.major == rhs.major ? lhs.minor < rhs.minor : lhs.major < rhs.major
    }

    /// Decodes the 12-byte `ProtocolVersion` message.
    ///
    /// Rejects malformed messages (wrong length, prefix or suffix, non-digit version
    /// fields) instead of guessing; the caller closes the connection.
    public static func decode(_ data: Data) throws(RFBDecodingError) -> RFBProtocolVersion {
        let bytes = [UInt8](data)
        guard bytes.count == 12 else {
            throw .invalidValue("ProtocolVersion must be 12 bytes, got \(bytes.count)")
        }
        let prefix: [UInt8] = [0x52, 0x46, 0x42, 0x20] // "RFB "
        guard Array(bytes[0..<4]) == prefix, bytes[7] == 0x2E, bytes[11] == 0x0A else {
            throw .invalidValue("ProtocolVersion framing")
        }
        guard let major = Self.decimal(bytes[4..<7]), let minor = Self.decimal(bytes[8..<11]) else {
            throw .invalidValue("ProtocolVersion digits")
        }
        return RFBProtocolVersion(major: major, minor: minor)
    }

    /// Negotiates the client's reply for `server`: the highest supported version not
    /// above what the server offered, or `nil` when the server is older than 3.3.
    ///
    /// Versions above 3.8 (for example Apple's 3.889) negotiate down to 3.8.
    public static func negotiate(forServerVersion server: RFBProtocolVersion) -> RFBProtocolVersion? {
        guard server.major >= 3, server >= .v3_3 else { return nil }
        return supported.first { $0 <= server }
    }

    private static func padded(_ value: Int) -> String {
        let digits = String(value)
        let padding = max(0, 3 - digits.count)
        return String(repeating: "0", count: padding) + digits
    }

    private static func decimal(_ bytes: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for byte in bytes {
            guard byte >= 0x30, byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return value
    }
}

/// Security types implemented by this client (IANA RFB registry numbers).
public enum RFBSecurityType: UInt8, Sendable, CaseIterable, Equatable {
    /// No authentication; data is unencrypted.
    case none = 1
    /// DES challenge/response using a password (unencrypted transport).
    case vncAuthentication = 2
}

/// Encodings the client requests with `SetEncodings`.
///
/// Raw and CopyRect are the only pixel encodings supported in this milestone.
/// Tight/ZRLE/Hextile/RRE are deliberately not requested: the server answers with
/// Raw when it cannot use one of these, which every RFB server must support.
public enum RFBEncoding: Int32, Sendable, CaseIterable, Equatable {
    /// Encoding 0: uncompressed pixels.
    case raw = 0
    /// Encoding 1: copy a rectangle from elsewhere in the framebuffer.
    case copyRect = 1
    /// Pseudo-encoding −223: the framebuffer size may change mid-session.
    case desktopSize = -223
    /// Pseudo-encoding 0xC0A1E5CE: `ServerCutText`/`ClientCutText` use the extended
    /// clipboard format (signed length, flags, zlib-compressed UTF-8 text).
    case extendedClipboard = -1_063_131_698

    /// Encodings sent in the initial `SetEncodings`, in preference order.
    public static let requested: [RFBEncoding] = [.raw, .copyRect, .desktopSize, .extendedClipboard]

    /// The signed 32-bit value on the wire (`0xC0A1E5CE` for extended clipboard).
    public var wireValue: Int32 { rawValue }
}

/// Client-to-server message types (`U8` message-type).
enum RFBClientMessageType: UInt8 {
    case setPixelFormat = 0
    case setEncodings = 2
    case framebufferUpdateRequest = 3
    case keyEvent = 4
    case pointerEvent = 5
    case clientCutText = 6
}

/// Server-to-client message types (`U8` message-type).
enum RFBServerMessageType: UInt8 {
    case framebufferUpdate = 0
    case setColourMapEntries = 1
    case bell = 2
    case serverCutText = 3
    case endOfContinuousUpdates = 150
    case serverFence = 248
    case xvpServerMessage = 250
}

/// Hard safety limits for hostile server data, shared by the session and codecs.
enum VNCLimits {
    /// Default maximum framebuffer edge.
    static let defaultMaxFramebufferDimension = 16_384
    /// Default maximum framebuffer allocation (8192² × 4 = 256 MiB).
    static let defaultMaxFramebufferBytes = 256 * 1024 * 1024
    /// `ServerInit` desktop name cap.
    static let maxServerNameBytes = 64 * 1024
    /// Security-failure reason cap.
    static let maxReasonBytes = 4 * 1024
    /// Rectangles per `FramebufferUpdate`; also bounds the dirty-rect list.
    static let maxRectanglesPerUpdate = 4_096
    /// Chunk size used to stream raw rectangle pixels into the framebuffer.
    static let maxRawChunkBytes = 256 * 1024
    /// Default clipboard text cap (1 MiB).
    static let defaultMaxClipboardTextBytes = 1_048_576
    /// Cap for the extended clipboard payload (compressed) before zlib inflate.
    static let maxClipboardPayloadBytes = 2 * 1024 * 1024 + 64 * 1024
    /// Cap for inflated clipboard data.
    static let maxClipboardInflatedBytes = 2 * 1024 * 1024
    /// Largest legacy cut-text message that is skipped instead of disconnecting.
    static let maxDiscardableClipboardBytes = 8 * 1024 * 1024
    /// Cursor pseudo-encoding dimensions accepted (skipped, not rendered).
    static let maxCursorDimension = 1_024
    /// Cursor pseudo-encoding payload cap (skipped, not rendered).
    static let maxCursorPayloadBytes = 16 * 1024 * 1024
}
