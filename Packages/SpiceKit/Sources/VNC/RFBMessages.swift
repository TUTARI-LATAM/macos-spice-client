import Foundation

/// Encoders for every client-to-server RFB message this client sends.
///
/// Encoders are pure functions (values in → bytes out) so the wire format is covered
/// by unit tests without a network. The session is the only writer, so messages are
/// written one at a time and order is preserved by ``VNCByteStream``.
enum RFBMessages {
    /// `SetPixelFormat` (type 0). Must not be sent while an update request is pending.
    static func setPixelFormat(_ format: RFBPixelFormat) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(RFBClientMessageType.setPixelFormat.rawValue)
        writer.writeZeros(3)
        format.encode(to: &writer)
        return writer.data
    }

    /// `SetEncodings` (type 2): preference-ordered encoding types.
    static func setEncodings(_ encodings: [RFBEncoding]) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(RFBClientMessageType.setEncodings.rawValue)
        writer.writeU8(0)
        writer.writeU16(UInt16(clamping: encodings.count))
        for encoding in encodings.prefix(Int(UInt16.max)) {
            writer.writeS32(encoding.wireValue)
        }
        return writer.data
    }

    /// `FramebufferUpdateRequest` (type 3). Callers pass a rectangle already cropped
    /// to the framebuffer; values that still exceed `UInt16` are clamped.
    static func framebufferUpdateRequest(
        incremental: Bool,
        x: Int,
        y: Int,
        width: Int,
        height: Int
    ) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(RFBClientMessageType.framebufferUpdateRequest.rawValue)
        writer.writeU8(incremental ? 1 : 0)
        writer.writeU16(UInt16(clamping: x))
        writer.writeU16(UInt16(clamping: y))
        writer.writeU16(UInt16(clamping: width))
        writer.writeU16(UInt16(clamping: height))
        return writer.data
    }

    /// `KeyEvent` (type 4) with an X11 keysym.
    static func keyEvent(keysym: UInt32, down: Bool) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(RFBClientMessageType.keyEvent.rawValue)
        writer.writeU8(down ? 1 : 0)
        writer.writeZeros(2)
        writer.writeU32(keysym)
        return writer.data
    }

    /// `PointerEvent` (type 5); bit 0 is the left button.
    static func pointerEvent(x: UInt16, y: UInt16, buttonMask: UInt8) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(RFBClientMessageType.pointerEvent.rawValue)
        writer.writeU8(buttonMask)
        writer.writeU16(x)
        writer.writeU16(y)
        return writer.data
    }

    /// Legacy `ClientCutText` (type 6) with ISO 8859-1 text and a positive length.
    static func clientCutText(_ text: Data) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(RFBClientMessageType.clientCutText.rawValue)
        writer.writeZeros(3)
        writer.writeU32(UInt32(clamping: text.count))
        writer.writeData(text)
        return writer.data
    }

    /// Extended `ClientCutText` (type 6): the 32-bit length is negative and its
    /// absolute value is the number of following payload bytes.
    static func extendedClientCutText(_ payload: Data) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(RFBClientMessageType.clientCutText.rawValue)
        writer.writeZeros(3)
        writer.writeS32(-Int32(clamping: payload.count))
        writer.writeData(payload)
        return writer.data
    }
}
