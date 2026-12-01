import Foundation

/// Native RFB/VNC client session.
///
/// The actor owns the handshake, the read loop, the framebuffer and all clipboard
/// state. The app supplies a ``VNCByteStream`` (TCP/TLS/WebSocket adapter) and
/// consumes ``VNCEvents``; input and clipboard changes are sent back through the
/// methods on this actor. A session is single-use: after ``close()`` or a disconnect
/// it cannot be restarted (create a new session).
///
/// Usage:
/// ```swift
/// let session = VNCSession(configuration: .init(password: "secret"), stream: stream)
/// let events = try await session.start()
/// for await event in events {
///     switch event {
///     case .connected(let info): …
///     case .frame(let update): renderer.apply(update)
///     case .clipboardText(let text): pasteboard.setString(text)
///     case .bell: NSSound.beep()
///     case .disconnected(let error): …
///     }
/// }
/// ```
///
/// Backpressure: ``VNCEvents`` is bounded and suspends the read loop when the
/// consumer is slow, so a fast or hostile server cannot grow client memory. Consume
/// events promptly (render from the frame event and return).
///
/// Clipboard: macOS pasteboard → guest is ``setClipboardText(_:)``; guest → macOS is
/// ``VNCEvent/clipboardText(_:)``. Echo loops are suppressed by comparing against the
/// last sent and received text. The extended clipboard (UTF-8, zlib) is used as soon
/// as the server advertises caps; before that a lossy ISO 8859-1 legacy
/// `ClientCutText` fallback is used.
public actor VNCSession {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        case closed
    }

    let configuration: VNCConfiguration
    let stream: any VNCByteStream
    let eventChannel: VNCEventChannel
    /// Event sequence; safe to hold before ``start()``.
    public nonisolated let events: VNCEvents

    var state: State = .idle
    var framebuffer: VNCFramebuffer?
    var info: VNCSessionInfo?
    var readTask: Task<Void, Never>?
    private var closeStarted = false
    private var closeFinished = false
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    var eventsFinished = false
    var frameSequence: UInt64 = 0

    // Clipboard state (extended + legacy paths).
    var extendedClipboardSupported = false
    var clipboardCapsSent = false
    var serverAcceptsClipboardText = false
    var serverReceiveTextMax: UInt32 = 0
    var localClipboardText: String?
    var lastSentClipboard: String?
    var lastNotifiedClipboard: String?
    var lastReceivedClipboard: String?
    var clipboardRequestOutstanding = false

    /// Creates a session for an already-open byte stream.
    ///
    /// The stream is not touched until ``start()``. The configuration is validated
    /// there, before any bytes are exchanged.
    public init(configuration: VNCConfiguration = VNCConfiguration(), stream: any VNCByteStream) {
        self.configuration = configuration
        self.stream = stream
        let channel = VNCEventChannel(capacity: max(1, configuration.eventBufferCapacity))
        eventChannel = channel
        events = VNCEvents(channel: channel)
    }

    /// The current framebuffer, or `nil` before the handshake completes.
    public var surface: VNCFramebuffer? { framebuffer }

    /// Handshake data (`ServerInit`), or `nil` before the session connects.
    public var sessionInfo: VNCSessionInfo? { info }

    /// Performs the RFB handshake, sends the initial format/encoding/update messages
    /// and starts the read loop. Returns the event sequence.
    ///
    /// - Throws: ``VNCError`` for protocol, authentication, configuration or
    ///   transport failures. The stream is closed on failure.
    public func start() async throws -> VNCEvents {
        switch state {
        case .idle:
            break
        case .connecting, .connected:
            throw VNCError.alreadyStarted
        case .closed:
            throw VNCError.sessionClosed
        }
        try configuration.validate()
        state = .connecting
        do {
            try await performHandshake()
        } catch {
            state = .closed
            await stream.close()
            await eventChannel.finish(with: nil)
            throw (error as? VNCError) ?? VNCError.map(error)
        }
        guard let info else {
            state = .closed
            await stream.close()
            throw VNCError.protocolError("handshake finished without ServerInit")
        }
        state = .connected
        await eventChannel.send(.connected(info))
        readTask = Task { await self.runReadLoop() }
        return events
    }

    /// Closes the session deterministically.
    ///
    /// Finishes the event sequence with `.disconnected(nil)` (if not already
    /// disconnected), closes the stream to unblock the reader, cancels the read loop
    /// and waits for it to exit. Idempotent; concurrent callers wait for the first
    /// close to complete.
    public func close() async {
        if closeStarted {
            // A second close after the first one completed must return immediately;
            // waiting for a continuation that can no longer be resumed would hang.
            guard !closeFinished else { return }
            await withCheckedContinuation { continuation in
                if closeFinished {
                    continuation.resume()
                } else {
                    closeWaiters.append(continuation)
                }
            }
            return
        }
        closeStarted = true
        state = .closed
        await finishEvents(disconnected: nil)
        await stream.close()
        readTask?.cancel()
        await readTask?.value
        readTask = nil
        closeFinished = true
        let waiters = closeWaiters
        closeWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    // MARK: - Input

    /// Sends a pointer position/button-state event.
    ///
    /// Coordinates are clamped to the framebuffer. Button bits: 0 left, 1 middle,
    /// 2 right, 3 scroll up, 4 scroll down, 5 scroll left, 6 scroll right, 7 back.
    public func sendPointerEvent(x: Int, y: Int, buttonMask: UInt8) async throws {
        let surface = try requireConnected()
        let clampedX = min(max(x, 0), max(0, surface.width - 1))
        let clampedY = min(max(y, 0), max(0, surface.height - 1))
        try await send(
            RFBMessages.pointerEvent(
                x: UInt16(clamping: clampedX),
                y: UInt16(clamping: clampedY),
                buttonMask: buttonMask
            )
        )
    }

    /// Sends a key event with an X11 keysym. Repeated down events model key repeat.
    public func sendKeyEvent(keysym: UInt32, down: Bool) async throws {
        _ = try requireConnected()
        try await send(RFBMessages.keyEvent(keysym: keysym, down: down))
    }

    /// Maps a macOS key event to an X11 keysym (via ``VNCKeyMapping``) and sends it.
    ///
    /// Unmappable keys (Fn, dead keys without a printable result) are ignored.
    public func sendKeyEvent(forMacKeyCode keyCode: UInt16, characters: String?, down: Bool) async throws {
        guard let keysym = VNCKeyMapping.keysym(forMacKeyCode: keyCode, characters: characters) else {
            return
        }
        try await sendKeyEvent(keysym: keysym, down: down)
    }

    /// Sends a `FramebufferUpdateRequest` for a rectangle (full framebuffer by
    /// default). The session also pipelines one incremental request per update; call
    /// this explicitly after losing framebuffer contents (for example after a resize).
    public func requestFramebufferUpdate(incremental: Bool = true, rect: VNCRect? = nil) async throws {
        let surface = try requireConnected()
        let requested = (rect ?? VNCRect(size: surface.size)).cropped(to: surface.size)
        try await send(
            RFBMessages.framebufferUpdateRequest(
                incremental: incremental,
                x: requested.x,
                y: requested.y,
                width: requested.width,
                height: requested.height
            )
        )
    }

    // MARK: - Internals

    func requireConnected() throws -> VNCFramebuffer {
        switch state {
        case .connected:
            guard let framebuffer else {
                throw VNCError.protocolError("session has no framebuffer")
            }
            return framebuffer
        case .closed:
            throw VNCError.sessionClosed
        case .idle, .connecting:
            throw VNCError.notStarted
        }
    }

    /// Reads exactly `count` bytes, mapping stream errors to ``VNCError``.
    func readExactly(_ count: Int) async throws -> Data {
        do {
            return try await stream.readExactly(count)
        } catch {
            throw VNCError.map(error)
        }
    }

    /// Writes one message during the handshake (no event-termination side effects).
    func write(_ data: Data) async throws {
        do {
            try await stream.write(data)
        } catch {
            throw VNCError.map(error)
        }
    }

    /// Writes one message after the session is streaming; a write failure terminates
    /// the session and is reported through the event stream.
    func send(_ data: Data) async throws {
        do {
            try await stream.write(data)
        } catch {
            let mapped = VNCError.map(error)
            await terminate(mapped)
            throw mapped
        }
    }

    /// Marks the session closed and delivers `.disconnected` exactly once.
    func terminate(_ reason: VNCError?) async {
        if state != .closed {
            state = .closed
        }
        await finishEvents(disconnected: reason)
        await stream.close()
    }

    func finishEvents(disconnected reason: VNCError?) async {
        guard !eventsFinished else { return }
        eventsFinished = true
        await eventChannel.finish(with: .disconnected(reason))
    }
}
