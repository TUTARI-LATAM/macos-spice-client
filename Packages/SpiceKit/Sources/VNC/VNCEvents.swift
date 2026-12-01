import Foundation

/// What `ServerInit` told us about the connection, delivered with ``VNCEvent/connected``.
public struct VNCSessionInfo: Sendable, Equatable {
    /// Negotiated protocol version (3.3, 3.7 or 3.8).
    public let protocolVersion: RFBProtocolVersion
    /// Security type actually used.
    public let securityType: RFBSecurityType
    /// Framebuffer width in pixels.
    public let width: Int
    /// Framebuffer height in pixels.
    public let height: Int
    /// Desktop name reported by the server (bounded, decoded as UTF-8 with a
    /// Latin-1 fallback because the protocol does not mandate an encoding).
    public let serverName: String
    /// The server's natural pixel format (informational; updates use `pixelFormat`).
    public let serverPixelFormat: RFBPixelFormat
    /// The format updates are decoded in: always 32 bpp BGRA (see ``RFBPixelFormat/bgra32``).
    public let pixelFormat: RFBPixelFormat
    /// The `ClientInit` shared flag that was sent.
    public let shared: Bool
}

/// One framebuffer update delivered to the UI.
///
/// `framebuffer` is the live, reusable surface the session keeps updating; its
/// contents already include this update (and possibly later ones if the UI lags).
/// `dirtyRects` lists the regions changed by this update, in framebuffer coordinates.
/// A `.frame` event is produced after every complete `FramebufferUpdate` message, so
/// rendering can be dirty-rectangle driven. ``isResize`` marks a `DesktopSize`
/// change: the framebuffer object is new and its previous contents are undefined
/// (RFB invalidates them), so the UI must redraw the whole surface.
public struct VNCFrameUpdate: Sendable {
    /// The surface the session owns; read pixels through `copyPixels(in:)` or
    /// `withUnsafeBytes(_:)`.
    public let framebuffer: VNCFramebuffer
    /// Rectangles changed by this update (never larger than the framebuffer).
    public let dirtyRects: [VNCRect]
    /// `true` when the server changed the framebuffer size in this update.
    public let isResize: Bool
    /// Monotonically increasing update counter (per session).
    public let sequence: UInt64
}

/// Events produced by ``VNCSession``.
///
/// The stream is a bounded, backpressured sequence: the reader suspends instead of
/// buffering without limit if the consumer falls behind, so a hostile or fast server
/// cannot grow client memory.
public enum VNCEvent: Sendable {
    /// Handshake completed; the session is now streaming.
    case connected(VNCSessionInfo)
    /// A framebuffer update was applied.
    case frame(VNCFrameUpdate)
    /// The guest/remote clipboard now contains `text` (UTF-8, `\n` line endings).
    case clipboardText(String)
    /// The server asked the client to ring the bell.
    case bell
    /// The session ended. `nil` means a clean close (client `close()` or server EOF);
    /// a value explains an error.
    case disconnected(VNCError?)
}

/// Async sequence of ``VNCEvent`` values.
public struct VNCEvents: AsyncSequence, Sendable {
    public typealias Element = VNCEvent
    let channel: VNCEventChannel

    public func makeAsyncIterator() -> Iterator {
        Iterator(channel: channel)
    }

    /// Single-consumer async iterator.
    public struct Iterator: AsyncIteratorProtocol {
        let channel: VNCEventChannel

        public mutating func next() async -> VNCEvent? {
            await channel.next()
        }
    }
}

/// Bounded single-producer/single-consumer mailbox behind ``VNCEvents``.
///
/// Producers suspend once `capacity` events are queued; a slow consumer therefore
/// slows the RFB read loop (and, through TCP/WebSocket flow control, the server)
/// instead of growing memory. `finish(with:)` appends the final `.disconnected`
/// event even when the queue is full, so termination is always observable. All
/// waiters are resumed on finish/cancel, making `close()` deterministic.
actor VNCEventChannel {
    private let capacity: Int
    private var buffer: [VNCEvent] = []
    private var consumerWaiter: CheckedContinuation<Void, Never>?
    private var producerWaiter: CheckedContinuation<Void, Never>?
    private var finished = false

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        buffer.reserveCapacity(min(self.capacity, 64))
    }

    func next() async -> VNCEvent? {
        if consumerWaiter != nil {
            return nil // one consumer only; a second one must not spin
        }
        return await withTaskCancellationHandler {
            while true {
                if Task.isCancelled { return nil }
                if !buffer.isEmpty {
                    let event = buffer.removeFirst()
                    wakeProducer()
                    return event
                }
                if finished { return nil }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if finished || !buffer.isEmpty || Task.isCancelled {
                        continuation.resume()
                    } else {
                        consumerWaiter = continuation
                    }
                }
            }
        } onCancel: {
            Task { await self.wakeConsumer() }
        }
    }

    func send(_ event: VNCEvent) async {
        await withTaskCancellationHandler {
            while true {
                if Task.isCancelled || finished { return }
                if buffer.count < capacity {
                    buffer.append(event)
                    wakeConsumer()
                    return
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if finished || buffer.count < capacity || Task.isCancelled {
                        continuation.resume()
                    } else {
                        producerWaiter = continuation
                    }
                }
            }
        } onCancel: {
            Task { await self.wakeProducer() }
        }
    }

    /// Ends the sequence, delivering `finalEvent` first (even if the queue is full).
    func finish(with finalEvent: VNCEvent?) {
        guard !finished else { return }
        finished = true
        if let finalEvent {
            buffer.append(finalEvent)
        }
        wakeConsumer()
        wakeProducer()
    }

    private func wakeConsumer() {
        guard let waiter = consumerWaiter else { return }
        consumerWaiter = nil
        waiter.resume()
    }

    private func wakeProducer() {
        guard let waiter = producerWaiter else { return }
        producerWaiter = nil
        waiter.resume()
    }
}
