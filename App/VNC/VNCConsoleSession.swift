import Foundation
import VNC

/// App-facing events of a VNC console session.
///
/// ``VNCSession`` produces ``VNCEvent`` values with the raw RFB types; this reduces them
/// to what the console window actually consumes. Keeping the console model on this small
/// enum (instead of on ``VNCEvent``/``VNCEvents``) is what lets hosted tests drive the
/// model with scripted events without a real RFB server.
enum VNCConsoleEvent: Sendable {
    case connected(VNCSessionInfo)
    case frame(VNCFrameUpdate)
    case clipboardText(String)
    case bell
    /// The session ended. `nil` is a clean close; a string is a user-presentable reason.
    case disconnected(String?)
}

/// The operations the console window needs from a VNC session. ``VNCSession`` is an
/// actor, so every requirement is `async`; the adapter maps the RFB event stream.
protocol VNCConsoleSession: AnyObject, Sendable {
    /// Console events. Iterated once by the model after ``start()``.
    var events: AsyncStream<VNCConsoleEvent> { get }
    func start() async throws
    func close() async
    func sendPointerEvent(x: Int, y: Int, buttonMask: UInt8) async throws
    func sendKeyEvent(keysym: UInt32, down: Bool) async throws
    func sendKeyEvent(forMacKeyCode keyCode: UInt16, characters: String?, down: Bool) async throws
    func setClipboardText(_ text: String) async throws
}

/// Adapts the native ``VNCSession`` to ``VNCConsoleSession``.
///
/// Holds only the session actor and derived values, so it is safe to pass across
/// isolation domains; the event bridge task is created per `events` access and is
/// cancelled when the consumer stops iterating.
final class VNCConsoleSessionAdapter: VNCConsoleSession, @unchecked Sendable {
    private let session: VNCSession

    init(session: VNCSession) {
        self.session = session
    }

    var events: AsyncStream<VNCConsoleEvent> {
        let source = session.events
        return AsyncStream { continuation in
            let task = Task {
                for await event in source {
                    switch event {
                    case let .connected(info):
                        continuation.yield(.connected(info))
                    case let .frame(update):
                        continuation.yield(.frame(update))
                    case let .clipboardText(text):
                        continuation.yield(.clipboardText(text))
                    case .bell:
                        continuation.yield(.bell)
                    case let .disconnected(error):
                        continuation.yield(.disconnected(error?.errorDescription))
                        continuation.finish()
                        return
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func start() async throws {
        _ = try await session.start()
    }

    func close() async {
        await session.close()
    }

    func sendPointerEvent(x: Int, y: Int, buttonMask: UInt8) async throws {
        try await session.sendPointerEvent(x: x, y: y, buttonMask: buttonMask)
    }

    func sendKeyEvent(keysym: UInt32, down: Bool) async throws {
        try await session.sendKeyEvent(keysym: keysym, down: down)
    }

    func sendKeyEvent(forMacKeyCode keyCode: UInt16, characters: String?, down: Bool) async throws {
        try await session.sendKeyEvent(forMacKeyCode: keyCode, characters: characters, down: down)
    }

    func setClipboardText(_ text: String) async throws {
        try await session.setClipboardText(text)
    }
}

/// Creates a fresh VNC console session when the window connects or reconnects.
///
/// The Proxmox implementation fetches a **fresh** `vncproxy` ticket on every attempt:
/// Proxmox VNC tickets are short-lived, and a stale ticket would make the websocket
/// upgrade fail.
@MainActor
protocol VNCConsoleConnector: AnyObject {
    /// Window title (usually the VM name).
    var title: String { get }
    /// Short, non-secret endpoint description for the toolbar/help ("host:8006 · VNC 101").
    var endpointDescription: String { get }
    func openSession(clipboardEnabled: Bool) async throws -> any VNCConsoleSession
}
