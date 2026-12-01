import Foundation

/// Formatted data types of the RFB Extended Clipboard pseudo-encoding.
public enum VNCExtendedClipboardFormat: UInt32, Sendable, CaseIterable, Hashable {
    /// UTF-8 text with a terminating NUL and CRLF line endings.
    case text = 1
    /// Microsoft Rich Text Format.
    case rtf = 2
    /// Microsoft HTML clipboard fragment.
    case html = 4
    /// Microsoft Device Independent Bitmap v5.
    case dib = 8
    /// Reserved file list format.
    case files = 16
}

/// Flags word of an extended `ClientCutText`/`ServerCutText` message.
public struct VNCExtendedClipboardFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let text = VNCExtendedClipboardFlags(rawValue: VNCExtendedClipboardFormat.text.rawValue)
    public static let rtf = VNCExtendedClipboardFlags(rawValue: VNCExtendedClipboardFormat.rtf.rawValue)
    public static let html = VNCExtendedClipboardFlags(rawValue: VNCExtendedClipboardFormat.html.rawValue)
    public static let dib = VNCExtendedClipboardFlags(rawValue: VNCExtendedClipboardFormat.dib.rawValue)
    public static let files = VNCExtendedClipboardFlags(rawValue: VNCExtendedClipboardFormat.files.rawValue)
    public static let caps = VNCExtendedClipboardFlags(rawValue: 1 << 24)
    public static let request = VNCExtendedClipboardFlags(rawValue: 1 << 25)
    public static let peek = VNCExtendedClipboardFlags(rawValue: 1 << 26)
    public static let notify = VNCExtendedClipboardFlags(rawValue: 1 << 27)
    public static let provide = VNCExtendedClipboardFlags(rawValue: 1 << 28)

    /// Bits 0–15: data formats.
    public static let formatsMask = VNCExtendedClipboardFlags(rawValue: 0x0000_FFFF)
    /// Bits 24–31: actions.
    public static let actionsMask = VNCExtendedClipboardFlags(rawValue: 0xFF00_0000)
}

/// A decoded extended clipboard message payload (after the message header).
public enum VNCExtendedClipboardMessage: Sendable, Equatable {
    /// Capability advertisement: for each format the sender accepts, the maximum
    /// unsolicited byte size.
    case caps(formatSizes: [VNCExtendedClipboardFormat: UInt32])
    /// The sender asks for the listed formats.
    case request(VNCExtendedClipboardFlags)
    /// The sender asks which formats are available.
    case peek
    /// The sender announces the available formats.
    case notify(VNCExtendedClipboardFlags)
    /// The sender supplies clipboard data; `text` is set when the text format was
    /// included and decoded successfully.
    case provide(text: String?)
}

/// Codec for the RFB Extended Clipboard pseudo-encoding (`0xC0A1E5CE`).
///
/// Payload layout (rfbproto.rst, "Extended Clipboard Pseudo-Encoding"):
/// a `U32` flags word, then either a list of `U32` maximum sizes (`caps`), no data
/// (`request`/`peek`/`notify`), or a zlib stream holding `U32 size`/`size bytes`
/// pairs in ascending format-bit order (`provide`). Text is UTF-8, CRLF line endings,
/// NUL terminated; the size includes the NUL.
///
/// All payloads are bounded before inflating and decoding is total: malformed data
/// throws instead of trapping, and the session treats a malformed clipboard message
/// as ignored (the message length is already known, so protocol sync is intact).
enum VNCExtendedClipboardCodec {
    /// Capability message advertising only text, with the given unsolicited maximum.
    static func encodeCaps(textMaxBytes: UInt32) -> Data {
        var writer = RFBByteWriter()
        writer.writeU32(VNCExtendedClipboardFlags([.caps, .text]).rawValue)
        writer.writeU32(textMaxBytes)
        return writer.data
    }

    /// `request` action for the given formats.
    static func encodeRequest(_ formats: VNCExtendedClipboardFlags) -> Data {
        var writer = RFBByteWriter()
        writer.writeU32((formats.intersection(.formatsMask).union(.request)).rawValue)
        return writer.data
    }

    /// `notify` action for the given formats.
    static func encodeNotify(_ formats: VNCExtendedClipboardFlags) -> Data {
        var writer = RFBByteWriter()
        writer.writeU32((formats.intersection(.formatsMask).union(.notify)).rawValue)
        return writer.data
    }

    /// `peek` action.
    static func encodePeek() -> Data {
        var writer = RFBByteWriter()
        writer.writeU32(VNCExtendedClipboardFlags.peek.rawValue)
        return writer.data
    }

    /// `provide` action carrying UTF-8 text (zlib compressed, CRLF, NUL terminated).
    static func encodeProvide(text: String, maxBytes: Int) throws -> Data {
        let outgoing = VNCClipboardText.extendedOutgoing(text)
        var textData = Data(outgoing.utf8)
        guard textData.count + 1 <= maxBytes else {
            throw VNCError.clipboardTooLarge(bytes: textData.count + 1)
        }
        textData.append(0)
        // The zlib stream holds a U32 size and the data for each format in bit order.
        var body = RFBByteWriter()
        body.writeU32(UInt32(textData.count))
        body.writeData(textData)
        let compressed: Data
        do {
            compressed = try VNCZlib.compress(body.data)
        } catch let error as VNCError {
            throw error
        } catch {
            throw VNCError.compressionFailure("compress")
        }
        var writer = RFBByteWriter()
        writer.writeU32(VNCExtendedClipboardFlags([.text, .provide]).rawValue)
        writer.writeData(compressed)
        return writer.data
    }

    /// Decodes an extended payload with the configured bounds.
    static func decode(
        _ payload: Data,
        maxTextBytes: Int,
        maxInflatedBytes: Int
    ) throws -> VNCExtendedClipboardMessage {
        var reader = RFBByteReader(payload)
        let rawFlags = try reader.readU32()
        let flags = VNCExtendedClipboardFlags(rawValue: rawFlags)
        let actions = flags.intersection(.actionsMask)

        if flags.contains(.caps) {
            guard actions == .caps else {
                throw VNCError.protocolError("clipboard caps with an action")
            }
            var sizes: [VNCExtendedClipboardFormat: UInt32] = [:]
            for bit in 0..<16 where rawFlags & (1 << UInt32(bit)) != 0 {
                guard let format = VNCExtendedClipboardFormat(rawValue: 1 << UInt32(bit)) else {
                    throw VNCError.protocolError("clipboard caps with unknown format bit \(bit)")
                }
                sizes[format] = try reader.readU32()
            }
            guard reader.isAtEnd else {
                throw VNCError.protocolError("clipboard caps has trailing data")
            }
            return .caps(formatSizes: sizes)
        }

        guard actions.rawValue.nonzeroBitCount == 1 else {
            throw VNCError.protocolError("clipboard message must set exactly one action")
        }
        let formats = flags.intersection(.formatsMask)
        if flags.contains(.request) {
            guard reader.isAtEnd else {
                throw VNCError.protocolError("clipboard request has data")
            }
            return .request(formats)
        }
        if flags.contains(.peek) {
            guard reader.isAtEnd else {
                throw VNCError.protocolError("clipboard peek has data")
            }
            return .peek
        }
        if flags.contains(.notify) {
            guard reader.isAtEnd else {
                throw VNCError.protocolError("clipboard notify has data")
            }
            return .notify(formats)
        }
        guard flags.contains(.provide) else {
            throw VNCError.protocolError("unknown clipboard action")
        }
        guard !reader.isAtEnd else {
            throw VNCError.protocolError("clipboard provide has no data")
        }
        let compressed = try reader.readData(count: reader.remaining)
        let inflated = try VNCZlib.decompress(compressed, maxOutput: maxInflatedBytes)
        var body = RFBByteReader(inflated)
        var text: String?
        for bit in 0..<16 where rawFlags & (1 << UInt32(bit)) != 0 {
            let size = try body.readU32()
            guard Int(size) <= body.remaining else {
                throw VNCError.protocolError("clipboard data exceeds the inflated stream")
            }
            let data = try body.readData(count: Int(size))
            if bit == 0 {
                guard data.count <= maxTextBytes + 1 else {
                    throw VNCError.clipboardTooLarge(bytes: data.count)
                }
                text = VNCClipboardText.decodeExtended(data)
            }
        }
        guard body.isAtEnd else {
            throw VNCError.protocolError("clipboard provide has trailing data")
        }
        return .provide(text: text)
    }
}

/// Text conversion helpers shared by the extended and legacy clipboard paths.
enum VNCClipboardText {
    /// Normalizes CRLF (and lone CRLF pairs) to `\n` for the macOS pasteboard and
    /// for deduplication comparisons.
    ///
    /// The replacements run unconditionally: `"\r\n"` is a single extended grapheme
    /// cluster in Swift, so a `contains("\r")` fast path would miss CRLF entirely.
    static func normalizeIncoming(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value == 0x0D }) else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Converts Mac-style `\n` line endings to the CRLF the extended clipboard specifies.
    static func extendedOutgoing(_ text: String) -> String {
        normalizeIncoming(text).replacingOccurrences(of: "\n", with: "\r\n")
    }

    /// Decodes extended text: strips the terminating NUL, UTF-8 first, Latin-1 fallback
    /// (historical servers send code pages), then normalizes line endings.
    static func decodeExtended(_ data: Data) -> String? {
        var body = data
        if body.last == 0 {
            body.removeLast()
        }
        guard let string = decodeAny(body) else { return nil }
        return normalizeIncoming(string)
    }

    /// Decodes legacy ISO 8859-1 `ServerCutText`.
    static func decodeLegacy(_ data: Data) -> String {
        let string = String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
        return normalizeIncoming(string)
    }

    /// ISO 8859-1 encoding for the legacy path, or `nil` when a scalar cannot be
    /// represented (then the caller keeps the text local instead of corrupting it).
    static func latin1Data(_ text: String) -> Data? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            guard scalar.value <= 0xFF else { return nil }
            bytes.append(UInt8(scalar.value))
        }
        return Data(bytes)
    }

    private static func decodeAny(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1)
    }
}
