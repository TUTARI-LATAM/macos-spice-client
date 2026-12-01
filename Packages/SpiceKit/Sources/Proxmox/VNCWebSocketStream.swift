import Foundation
import VNC

/// A ``VNCByteStream`` backed by a WebSocket binary stream (Proxmox `vncwebsocket`).
///
/// The RFB core is transport-agnostic and treats this as an ordered byte stream: a
/// binary WebSocket message may carry a partial RFB message, several RFB messages, or a
/// fragment of a framebuffer update, so incoming messages are buffered and
/// ``readExactly(_:)`` returns exactly the requested number of bytes. Outgoing RFB
/// client messages are sent as one binary WebSocket frame each. Text frames, URL scheme
/// upgrades and unrequested message types are protocol violations.
///
/// The transport is injectable (``VNCWebSocketTransport``) so the buffering and close
/// semantics are tested without a network or a VNC server. ``ProxmoxClient`` creates the
/// real ``URLSessionWebSocketTask``-backed transport from its own `URLSession`, which
/// means the WebSocket upgrade is validated by the exact same `TrustDelegate` (system
/// trust / cluster CA / pinned fingerprint) as the REST API: there is no second,
/// weaker TLS path.
public actor VNCWebSocketStream: VNCByteStream {
    /// Largest binary message accepted from the proxy (64 MiB).
    ///
    /// The VNC core bounds what a server can make it allocate (framebuffer ≤ 16384²,
    /// 256 MiB, bounded raw chunks); 64 MiB keeps a single proxy frame from exceeding
    /// what an RFB framebuffer update can plausibly need while still allowing a proxy
    /// that coalesces a whole update into one frame.
    public static let defaultMaxMessageBytes = 64 * 1024 * 1024
    /// Largest number of unconsumed bytes buffered between transport frames.
    public static let defaultMaxBufferedBytes = 64 * 1024 * 1024

    /// One WebSocket binary stream. Implementations must serialize `sendBinary(_:)`,
    /// allow one concurrent `receiveBinary()` and make `cancel()` unblock it.
    protocol Transport: Sendable {
        func resume()
        func sendBinary(_ data: Data) async throws
        func receiveBinary() async throws -> Data
        func cancel()
    }

    private let transport: any Transport
    private let maxMessageBytes: Int
    private let maxBufferedBytes: Int
    private var buffer = Data()
    private var bufferIndex = 0
    private var closed = false

    /// Wraps an already configured transport. The transport is resumed immediately: the
    /// VNC core calls ``readExactly(_:)`` right after construction, so the WebSocket
    /// upgrade must already be in flight (``VNCSession`` requires the stream not to have
    /// been used before `start()`, which remains true — no bytes flow before the RFB
    /// handshake reads them).
    init(transport: any Transport,
         maxMessageBytes: Int = VNCWebSocketStream.defaultMaxMessageBytes,
         maxBufferedBytes: Int = VNCWebSocketStream.defaultMaxBufferedBytes) {
        self.transport = transport
        self.maxMessageBytes = max(1, min(maxMessageBytes, VNCWebSocketStream.defaultMaxMessageBytes))
        self.maxBufferedBytes = max(1, min(maxBufferedBytes, VNCWebSocketStream.defaultMaxBufferedBytes))
        transport.resume()
    }

    // MARK: - VNCByteStream

    public func readExactly(_ count: Int) async throws -> Data {
        guard count >= 0 else { throw VNCStreamError.invalidCount(count) }
        guard count > 0 else { return Data() }

        while true {
            if closed { throw VNCStreamError.closed }
            if bufferedCount >= count {
                let start = buffer.startIndex + bufferIndex
                let output = Data(buffer[start..<(start + count)])
                bufferIndex += count
                compactIfNeeded()
                return output
            }
            if Task.isCancelled { throw VNCStreamError.cancelled }
            let message: Data
            do {
                message = try await transport.receiveBinary()
            } catch {
                if closed { throw VNCStreamError.closed }
                if Task.isCancelled { throw VNCStreamError.cancelled }
                throw VNCStreamError.endOfStream
            }
            if closed { throw VNCStreamError.closed }
            guard message.count <= maxMessageBytes else {
                throw VNCStreamError.endOfStream
            }
            guard message.count <= maxBufferedBytes - bufferedCount else {
                // The core consumes promptly, so this only happens with a hostile or
                // broken proxy; ending the stream closes the session deterministically.
                throw VNCStreamError.endOfStream
            }
            buffer.append(message)
        }
    }

    public func write(_ data: Data) async throws {
        guard !closed else { throw VNCStreamError.closed }
        do {
            try await transport.sendBinary(data)
        } catch {
            if closed { throw VNCStreamError.closed }
            throw VNCStreamError.endOfStream
        }
    }

    public func close() async {
        guard !closed else { return }
        closed = true
        buffer.removeAll(keepingCapacity: false)
        bufferIndex = 0
        transport.cancel()
    }

    private var bufferedCount: Int { buffer.count - bufferIndex }

    private func compactIfNeeded() {
        guard bufferIndex > 0 else { return }
        if bufferIndex == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            bufferIndex = 0
        } else if bufferIndex > 64 * 1024 {
            buffer = Data(buffer.dropFirst(bufferIndex))
            bufferIndex = 0
        }
    }
}

// MARK: - URLSession transport

#if canImport(Security)
/// `URLSessionWebSocketTask`-backed transport.
///
/// Not `Sendable` by declaration: `URLSessionWebSocketTask` is an ObjC class whose
/// thread-safety is documented by URLSession (send/receive may be used concurrently and
/// this stream serializes sends itself), and every stored value is immutable. The
/// invariant is that no mutable state exists in this wrapper.
final class URLSessionWebSocketTransport: VNCWebSocketStream.Transport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask, maxMessageBytes: Int) {
        self.task = task
        task.maximumMessageSize = maxMessageBytes
    }

    func resume() { task.resume() }

    func sendBinary(_ data: Data) async throws {
        try await task.send(.data(data))
    }

    func receiveBinary() async throws -> Data {
        switch try await task.receive() {
        case let .data(data):
            return data
        case .string:
            // The Proxmox proxy sends RFB bytes as binary frames; a text frame means the
            // endpoint is not the byte stream we asked for.
            throw VNCStreamError.endOfStream
        @unknown default:
            throw VNCStreamError.endOfStream
        }
    }

    func cancel() {
        task.cancel(with: .goingAway, reason: nil)
    }
}
#endif
