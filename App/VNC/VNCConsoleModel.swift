import AppKit
import Observation
import VNC

/// One queued input/clipboard operation for the session actor.
///
/// All UI input goes through a single `AsyncStream` consumer so pointer, key and
/// clipboard messages keep the order the user produced them in (spawning one `Task` per
/// event would not guarantee that).
private enum VNCConsoleInput: Sendable {
    case pointer(x: Int, y: Int, buttonMask: UInt8)
    case key(keysym: UInt32, down: Bool)
    case macKey(code: UInt16, characters: String?, down: Bool)
    case clipboard(String)
}

/// State of the session clipboard, shown in the toolbar.
enum VNCClipboardState: Equatable, Sendable {
    /// The user turned sharing off for this session.
    case off
    /// Sharing is on but the window is not key, so the Mac clipboard is not read.
    case inactive
    /// Sharing is on and the window is key.
    case ready
    /// The Mac clipboard was offered to the guest.
    case sent(bytes: Int)
    /// Guest clipboard text was written to the Mac pasteboard.
    case received(bytes: Int)
}

/// Drives one native VNC console window (RFB over the Proxmox `vncwebsocket`).
///
/// Owns the session lifecycle (connect → events → ended → reconnect), the ordered input
/// queue and the clipboard bridge, and exposes observable state for the SwiftUI window.
/// The session/connector are injected protocols so hosted tests exercise connection,
/// window-key gating and clipboard echo handling without a VNC server.
@MainActor
@Observable
final class VNCConsoleModel {
    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case ended(String?)
    }

    let title: String
    let endpointDescription: String
    var clipboardEnabled: Bool {
        didSet {
            guard clipboardEnabled != oldValue else { return }
            clipboard.isEnabled = clipboardEnabled
            if clipboardEnabled {
                pollClipboard()
            } else {
                clipboardState = .off
            }
            refreshClipboardState()
        }
    }
    private(set) var phase: Phase = .idle
    private(set) var sessionInfo: VNCSessionInfo?
    private(set) var clipboardState: VNCClipboardState = .off
    /// Latest non-fatal input/clipboard error, shown as an alert and dismissible.
    var inputError: String?
    /// Whether the console window is key; drives clipboard gating.
    var isWindowKey = false {
        didSet {
            guard isWindowKey != oldValue else { return }
            clipboard.isWindowKey = isWindowKey
            refreshClipboardState()
        }
    }

    /// Called when the guest rings the bell.
    var onBell: (() -> Void)?

    @ObservationIgnored private let connector: any VNCConsoleConnector
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let clipboard: VNCClipboardBridge
    @ObservationIgnored private var session: (any VNCConsoleSession)?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var inputTask: Task<Void, Never>?
    @ObservationIgnored private var inputContinuation: AsyncStream<VNCConsoleInput>.Continuation?
    @ObservationIgnored private var clipboardTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var stopped = false
    /// Guest surface size, for diagnostics/accessibility; not observed per frame.
    @ObservationIgnored private(set) var guestSize: (width: Int, height: Int)?
    @ObservationIgnored weak var displayView: VNCView?

    init(connector: any VNCConsoleConnector, settings: AppSettings = .shared,
         pasteboard: (any VNCClipboardPasteboard)? = nil) {
        self.connector = connector
        self.settings = settings
        title = connector.title
        endpointDescription = connector.endpointDescription
        let enabled = settings.shareClipboard
        clipboardEnabled = enabled
        clipboard = VNCClipboardBridge(pasteboard: pasteboard ?? GeneralVNCClipboardPasteboard())
        clipboard.isEnabled = enabled
        clipboard.send = { [weak self] text in self?.sendClipboardText(text) }
        clipboardState = enabled ? .ready : .off
    }

    /// The user's general Command-forwarding preference (read live, like the SPICE path).
    var sendsCommandKeyToGuest: Bool { settings.sendCommandKeyToGuest }
    /// The user's ⌘C/⌘V/⌘X → Ctrl mapping preference (read live).
    var mapsCommandEditingToControl: Bool { settings.mapCommandEditingToControl }

    // MARK: - Lifecycle

    /// Starts clipboard polling and the first connection. Called once by the window.
    func start() {
        guard !started, !stopped else { return }
        started = true
        startClipboardPolling()
        connect()
    }

    /// Connects (or reconnects) in the current window. A fresh ticket is fetched by the
    /// connector on every attempt.
    func connect() {
        guard !stopped else { return }
        generation += 1
        let current = generation
        closeSession()
        phase = .connecting
        inputError = nil
        let connector = connector
        let clipboardEnabled = clipboardEnabled
        eventTask = Task { [weak self] in
            await self?.run(connector: connector, clipboardEnabled: clipboardEnabled, generation: current)
        }
    }

    /// User pressed Reconnect after the session ended.
    func reconnect() {
        guard !stopped else { return }
        connect()
    }

    /// Stops everything (window close). The session is closed and no callback can revive
    /// the window afterwards.
    func stop() {
        guard !stopped else { return }
        stopped = true
        generation += 1
        clipboardTask?.cancel()
        clipboardTask = nil
        closeSession()
        clipboard.isWindowKey = false
        displayView?.releaseAllInput()
        displayView = nil
    }

    func attach(displayView: VNCView) {
        self.displayView = displayView
    }

    private func run(connector: any VNCConsoleConnector, clipboardEnabled: Bool,
                     generation current: Int) async {
        do {
            let session = try await connector.openSession(clipboardEnabled: clipboardEnabled)
            guard !Task.isCancelled, current == generation, !stopped else {
                await session.close()
                return
            }
            self.session = session
            try await session.start()
            guard !Task.isCancelled, current == generation, !stopped else { return }
            startInputLoop(for: session, generation: current)
            phase = .connected
            for await event in session.events {
                guard !Task.isCancelled, current == generation else { return }
                handle(event, generation: current)
            }
            endSession(message: nil, generation: current)
        } catch {
            guard current == generation, !stopped else { return }
            endSession(message: Self.message(for: error), generation: current)
        }
    }

    private func endSession(message: String?, generation current: Int) {
        guard current == generation, !stopped else { return }
        if case .ended = phase { return }
        phase = .ended(message)
        stopInputLoop()
        let session = self.session
        self.session = nil
        Task { await session?.close() }
    }

    /// Invalidates the current generation and closes the session (reconnect/stop).
    private func closeSession() {
        stopInputLoop()
        displayView?.releaseAllInput()
        let session = self.session
        self.session = nil
        if let session { Task { await session.close() } }
        clipboard.reset()
    }

    private static func message(for error: any Error) -> String {
        if let localized = error as? any LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    // MARK: - Events

    private func handle(_ event: VNCConsoleEvent, generation current: Int) {
        guard current == generation else { return }
        switch event {
        case let .connected(info):
            sessionInfo = info
            guestSize = (info.width, info.height)
            phase = .connected
        case let .frame(update):
            guestSize = (update.framebuffer.width, update.framebuffer.height)
            displayView?.apply(framebuffer: update.framebuffer,
                               dirtyRects: update.dirtyRects,
                               isResize: update.isResize)
        case let .clipboardText(text):
            guard clipboardEnabled else { return }
            if clipboard.receiveRemoteText(text) {
                clipboardState = .received(bytes: text.utf8.count)
            }
        case .bell:
            onBell?()
        case let .disconnected(message):
            endSession(message: message, generation: current)
        }
    }

    // MARK: - Input queue

    private func startInputLoop(for session: any VNCConsoleSession, generation current: Int) {
        stopInputLoop()
        let (stream, continuation) = AsyncStream.makeStream(
            of: VNCConsoleInput.self,
            bufferingPolicy: .bufferingNewest(1024)
        )
        inputContinuation = continuation
        inputTask = Task { [weak self] in
            for await input in stream {
                guard !Task.isCancelled, let self else { return }
                do {
                    switch input {
                    case let .pointer(x, y, mask):
                        try await session.sendPointerEvent(x: x, y: y, buttonMask: mask)
                    case let .key(keysym, down):
                        try await session.sendKeyEvent(keysym: keysym, down: down)
                    case let .macKey(code, characters, down):
                        try await session.sendKeyEvent(forMacKeyCode: code, characters: characters, down: down)
                    case let .clipboard(text):
                        try await session.setClipboardText(text)
                    }
                } catch {
                    guard current == self.generation, !self.stopped else { return }
                    self.inputError = Self.message(for: error)
                }
            }
        }
    }

    private func stopInputLoop() {
        inputContinuation?.finish()
        inputContinuation = nil
        inputTask?.cancel()
        inputTask = nil
    }

    func sendPointer(x: Int, y: Int, buttonMask: UInt8) {
        inputContinuation?.yield(.pointer(x: x, y: y, buttonMask: buttonMask))
    }

    func sendKey(keysym: UInt32, down: Bool) {
        inputContinuation?.yield(.key(keysym: keysym, down: down))
    }

    func sendMacKey(code: UInt16, characters: String?, down: Bool) {
        inputContinuation?.yield(.macKey(code: code, characters: characters, down: down))
    }

    private func sendClipboardText(_ text: String) {
        inputContinuation?.yield(.clipboard(text))
    }

    // MARK: - Clipboard

    private func startClipboardPolling() {
        clipboardTask?.cancel()
        clipboardTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                self?.pollClipboard()
            }
        }
    }

    /// One poll. Reads the pasteboard only when connected, sharing is on and the window
    /// is key.
    func pollClipboard() {
        guard phase == .connected, clipboardEnabled, isWindowKey else { return }
        if let text = clipboard.poll() {
            clipboardState = .sent(bytes: text.utf8.count)
        }
    }

    private func refreshClipboardState() {
        guard clipboardEnabled else {
            clipboardState = .off
            return
        }
        guard isWindowKey else {
            clipboardState = .inactive
            return
        }
        if case .sent = clipboardState { return }
        if case .received = clipboardState, isWindowKey { return }
        clipboardState = .ready
    }
}

extension VNCClipboardState {
    /// Toolbar label, e.g. "On", "Off", "Window inactive".
    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .inactive: String(localized: "Window inactive")
        case .ready: String(localized: "On")
        case .sent(let bytes): String(localized: "Sent \(bytes) B")
        case .received(let bytes): String(localized: "Received \(bytes) B")
        }
    }

    var symbol: String {
        switch self {
        case .off: "doc.on.clipboard"
        case .inactive: "doc.on.clipboard"
        case .ready: "doc.on.clipboard"
        case .sent: "doc.on.clipboard.fill"
        case .received: "doc.on.clipboard.fill"
        }
    }
}
