// WebDAV mux: the inner framing of the SPICE webdav channel.
//
// A frame is `int64 client_id` (little-endian) + `uint16 size` (little-endian) +
// `size` bytes. `size == 0` means the guest client went away (EOF). The maximum
// payload is `G_MAXUINT16` = 65535 because the size field is a `uint16`
// (spice-gtk/src/channel-webdav.c, `MAX_MUX_SIZE`).
//
// The channel (not this type) owns the SPICE messaging; these are the bytes that
// travel inside `SPICE_MSG/MSGC_SPICEVMC_DATA` (101).

/// One webdav mux frame.
public struct WebDAVFrame: Sendable, Hashable {
    /// Wire limit: the size field is a uint16.
    public static let maxPayloadBytes = Int(UInt16.max)

    public let clientID: Int64
    /// Payload bytes; empty means EOF for `clientID`.
    public let data: [UInt8]

    public init(clientID: Int64, data: [UInt8]) {
        self.clientID = clientID
        self.data = data
    }

    public init(clientID: Int64) {
        self.init(clientID: clientID, data: [])
    }

    public var isEOF: Bool { data.isEmpty }
}

/// Mux framing helpers shared by the encoder side of the channel.
public enum WebDAVMux {
    /// Header size: int64 client id + uint16 size.
    public static let headerBytes = 10

    /// Encodes one frame. Payloads over 65535 bytes are rejected: callers with
    /// larger chunks must use `encodeFrames`, which splits them, because silently
    /// truncating would corrupt the HTTP stream.
    public static func encodeFrame(_ frame: WebDAVFrame) throws(WireError) -> [UInt8] {
        guard frame.data.count <= WebDAVFrame.maxPayloadBytes else {
            throw .limitExceeded("webdav frame \(frame.data.count)")
        }
        return encodeUnchecked(frame)
    }

    /// Encodes a chunk, splitting it into consecutive frames when it exceeds the
    /// uint16 size limit. An empty chunk encodes a single EOF frame.
    ///
    /// The channel sends each returned array as one `SPICEVMC_DATA` message; the
    /// guest concatenates the payloads in order.
    public static func encodeFrames(_ frame: WebDAVFrame) -> [[UInt8]] {
        if frame.data.isEmpty {
            return [encodeUnchecked(WebDAVFrame(clientID: frame.clientID))]
        }
        var frames: [[UInt8]] = []
        frames.reserveCapacity((frame.data.count + WebDAVFrame.maxPayloadBytes - 1) / WebDAVFrame.maxPayloadBytes)
        var offset = 0
        while offset < frame.data.count {
            let end = min(offset + WebDAVFrame.maxPayloadBytes, frame.data.count)
            frames.append(encodeUnchecked(WebDAVFrame(clientID: frame.clientID,
                                                      data: Array(frame.data[offset ..< end]))))
            offset = end
        }
        return frames
    }

    /// Convenience overload for an engine chunk.
    public static func encodeFrames(clientID: Int64, data: [UInt8]) -> [[UInt8]] {
        encodeFrames(WebDAVFrame(clientID: clientID, data: data))
    }

    /// Encodes one frame without the size check; the caller has bounded `data`.
    private static func encodeUnchecked(_ frame: WebDAVFrame) -> [UInt8] {
        var writer = ByteWriter(capacity: headerBytes + frame.data.count)
        writer.writeI64(frame.clientID)
        writer.writeU16(UInt16(frame.data.count))
        writer.writeBytes(frame.data)
        return writer.bytes
    }
}

/// Incremental mux demultiplexer: feed it the payloads of `SPICEVMC_DATA`
/// messages in order and it returns whole frames. A frame may be split over any
/// number of messages, and one message may carry many frames.
///
/// The pending buffer is bounded (`maxPendingBytes`), so a hostile server that
/// sends a huge `size` without a body, or a flood that never completes a frame,
/// is rejected with `WireError.limitExceeded` instead of growing memory.
public struct WebDAVMuxDecoder: Sendable {
    /// Pending bytes retained between feeds. Must be at least one maximum-size
    /// frame plus its header; 256 KiB leaves room while bounding memory.
    public static let maxPendingBytes = 256 * 1024

    private var buffer: [UInt8] = []
    private var start = 0

    public init() {}

    /// Number of bytes currently waiting for the rest of a frame.
    public var pendingByteCount: Int { buffer.count - start }

    /// Drops all pending bytes (channel reset/close).
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        start = 0
    }

    /// Consumes frame bytes. Throws `WireError.limitExceeded` when the pending
    /// buffer would exceed its bound; the caller must close the channel then.
    public mutating func feed(_ bytes: [UInt8]) throws(WireError) -> [WebDAVFrame] {
        var frames: [WebDAVFrame] = []
        var index = 0
        while index < bytes.count {
            if pendingByteCount >= Self.maxPendingBytes {
                // No room left: a complete frame must be parser-able or the
                // stream is corrupt/oversized.
                guard try parseAvailable(into: &frames) else {
                    throw .limitExceeded("webdav mux pending \(pendingByteCount)")
                }
                if pendingByteCount >= Self.maxPendingBytes { continue }
            }
            let space = Self.maxPendingBytes - pendingByteCount
            let take = min(space, bytes.count - index)
            buffer.append(contentsOf: bytes[index ..< index + take])
            index += take
            _ = try parseAvailable(into: &frames)
        }
        _ = try parseAvailable(into: &frames)
        return frames
    }

    /// Parses every complete frame currently buffered. Returns whether at least
    /// one frame was consumed.
    @discardableResult
    private mutating func parseAvailable(into frames: inout [WebDAVFrame]) throws(WireError) -> Bool {
        var consumedAny = false
        while true {
            let available = buffer.count - start
            guard available >= WebDAVMux.headerBytes else { break }
            let clientID = Int64(bitPattern: readU64(at: start))
            let size = Int(UInt16(buffer[start + 8]) | UInt16(buffer[start + 9]) << 8)
            let total = WebDAVMux.headerBytes + size
            guard available >= total else { break }
            let payload: [UInt8]
            if size == 0 {
                payload = []
            } else {
                payload = Array(buffer[(start + WebDAVMux.headerBytes) ..< (start + total)])
            }
            frames.append(WebDAVFrame(clientID: clientID, data: payload))
            start += total
            consumedAny = true
        }
        compactIfNeeded()
        return consumedAny
    }

    private func readU64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0 ..< 8 {
            value |= UInt64(buffer[offset + index]) << (8 * index)
        }
        return value
    }

    private mutating func compactIfNeeded() {
        guard start > 0 else { return }
        if start == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            start = 0
        } else if start >= 64 * 1024 {
            buffer.removeFirst(start)
            start = 0
        }
    }
}
