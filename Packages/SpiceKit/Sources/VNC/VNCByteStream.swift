import Foundation

/// Ordered, reliable, transport-agnostic byte stream used by the RFB core.
///
/// This is the only I/O contract the VNC target needs: an app-side adapter can wrap
/// a TCP connection, a TLS record layer, or a WebSocket binary stream (Proxmox
/// `vncwebsocket`). The stream is a byte stream, **not** a message stream — one
/// `write(_:)` call is one contiguous run of bytes, but a read may be satisfied by
/// bytes that arrived in several transport frames, and a write may be split by the
/// transport. Implementations must therefore:
///
/// - return exactly `count` bytes from ``readExactly(_:)``, buffering across
///   transport frame/chunk boundaries, or throw when the peer closes;
/// - preserve write order (the RFB session serializes all writes, one message each);
/// - make ``close()`` idempotent and have it unblock every pending `readExactly`
///   with ``VNCStreamError/closed``;
/// - not interpret the bytes in any way (no message-boundary assumptions).
///
/// `readExactly` is intentionally the only read primitive: every RFB field and
/// payload is either fixed-size or length-prefixed, and the session bounds every
/// length before asking for it, so no unbounded buffering is possible here.
public protocol VNCByteStream: Sendable {
    /// Reads exactly `count` bytes, waiting until they are available.
    ///
    /// - Throws: ``VNCStreamError/endOfStream`` if the peer closed first,
    ///   ``VNCStreamError/closed`` after a local ``close()``, or
    ///   ``VNCStreamError/cancelled`` if the calling task was cancelled.
    func readExactly(_ count: Int) async throws -> Data

    /// Writes all bytes in `data`, preserving call order.
    func write(_ data: Data) async throws

    /// Closes the stream and unblocks pending readers. Idempotent.
    func close() async
}

/// In-memory `VNCByteStream` for tests and for feeding scripted server bytes.
///
/// Input may be appended in arbitrary chunks (before or after the RFB session starts)
/// to exercise split reads; output is recorded verbatim so tests can decode the
/// client's messages. A single reader task is assumed, matching the session.
public actor VNCInMemoryByteStream: VNCByteStream {
    private var pending = Data()
    private var pendingIndex = 0
    private var inputFinished = false
    private var closed = false
    private var written: [Data] = []
    private var writeError: VNCStreamError?
    private var readWaiters: [CheckedContinuation<Void, Never>] = []

    /// Creates an empty stream.
    public init() {}

    /// Creates a stream that already holds `input`.
    public init(input: Data) {
        if !input.isEmpty {
            pending = input
        }
    }

    /// Creates a stream from ordered input chunks (each chunk is available to a
    /// separate read wait, which exercises reads spanning transport chunks).
    public init(chunks: [Data]) {
        for chunk in chunks {
            pending.append(chunk)
        }
    }

    /// Appends bytes the server "sent". Ignored once the input is finished or closed.
    public func feed(_ data: Data) {
        guard !closed, !inputFinished, !data.isEmpty else { return }
        pending.append(data)
        wakeReaders()
    }

    /// Marks the end of the server's byte stream; pending and future reads throw
    /// ``VNCStreamError/endOfStream`` once buffered bytes are consumed.
    public func finishInput() {
        guard !inputFinished else { return }
        inputFinished = true
        wakeReaders()
    }

    /// Makes every subsequent `write` throw `error` (tests of write-failure paths).
    public func injectWriteError(_ error: VNCStreamError?) {
        writeError = error
    }

    /// Closes the stream locally; pending reads throw ``VNCStreamError/closed``.
    public func close() {
        guard !closed else { return }
        closed = true
        wakeReaders()
    }

    /// Concatenation of everything the client wrote, in order (clears the buffer).
    public func drainWritten() -> Data {
        let data = written.reduce(into: Data()) { $0.append($1) }
        written.removeAll()
        return data
    }

    /// Everything the client wrote, in write order, without clearing it.
    public func writtenChunks() -> [Data] {
        written
    }

    /// Number of buffered input bytes not yet consumed by the session.
    public func bufferedInputCount() -> Int {
        pending.count - pendingIndex
    }

    /// Whether `close()` has been called.
    public var isClosed: Bool {
        closed
    }

    public func readExactly(_ count: Int) async throws -> Data {
        guard count >= 0 else { throw VNCStreamError.invalidCount(count) }
        guard count > 0 else { return Data() }

        while true {
            if closed { throw VNCStreamError.closed }
            if pending.count - pendingIndex >= count {
                let start = pending.startIndex + pendingIndex
                let end = start + count
                let output = Data(pending[start..<end])
                pendingIndex += count
                compact()
                return output
            }
            if inputFinished { throw VNCStreamError.endOfStream }
            if Task.isCancelled { throw VNCStreamError.cancelled }
            await waitForInput()
        }
    }

    public func write(_ data: Data) throws {
        if closed { throw VNCStreamError.closed }
        if let writeError { throw writeError }
        written.append(data)
    }

    private func waitForInput() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if closed || inputFinished || Task.isCancelled
                    || pending.count - pendingIndex >= 1 {
                    continuation.resume()
                } else {
                    readWaiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.wakeReaders() }
        }
    }

    private func wakeReaders() {
        guard !readWaiters.isEmpty else { return }
        let waiters = readWaiters
        readWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func compact() {
        guard pendingIndex > 0 else { return }
        if pendingIndex == pending.count {
            pending.removeAll(keepingCapacity: true)
            pendingIndex = 0
        } else if pendingIndex > 64 * 1024 {
            pending = Data(pending.dropFirst(pendingIndex))
            pendingIndex = 0
        }
    }
}
