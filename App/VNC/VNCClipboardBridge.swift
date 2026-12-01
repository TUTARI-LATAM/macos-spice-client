import AppKit

/// Pasteboard operations the VNC clipboard bridge needs, isolated so hosted tests can
/// substitute an in-memory fake (the app's real implementation wraps `NSPasteboard`).
@MainActor
protocol VNCClipboardPasteboard: AnyObject {
    /// `NSPasteboard.changeCount`: changes on every pasteboard write by any app.
    var changeCount: Int { get }
    /// Current plain-text contents, or `nil` when there is no text.
    func string() -> String?
    /// Replaces the pasteboard with `text`; returns `false` when the write failed.
    @discardableResult
    func setString(_ text: String) -> Bool
}

/// Wraps a real `NSPasteboard` (the general pasteboard by default).
@MainActor
final class GeneralVNCClipboardPasteboard: VNCClipboardPasteboard {
    private let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func string() -> String? { pasteboard.string(forType: .string) }

    func setString(_ text: String) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}

/// Text-only clipboard bridge between the Mac pasteboard and one VNC session.
///
/// Policy (AGENTS.md §9 clipboard rules, applied to VNC):
/// - The Mac clipboard is only read while the VNC window is key and sharing is on;
///   there is no background monitoring when the window is not active or the user turned
///   sharing off.
/// - Guest text is only written to the Mac pasteboard while the window is key.
/// - Echo loops are suppressed on both sides: text equal to the last value sent to the
///   guest (guest echo) is not written back, text equal to the last guest value is not
///   offered to the guest, and the bridge remembers the pasteboard's change count after
///   its own write so the next poll does not send it back.
/// - Text only: images/RTF are not part of this MVP and are ignored.
@MainActor
final class VNCClipboardBridge {
    private let pasteboard: any VNCClipboardPasteboard
    /// Offers one local text to the session (queued through the model's input stream).
    var send: ((String) -> Void)?

    /// Whether the user allows clipboard sharing for this session.
    var isEnabled = true {
        didSet {
            if isEnabled {
                // Offer the current clipboard on the next poll after the user re-enables.
                handledChangeCount = -1
            } else {
                lastSentText = nil
            }
        }
    }
    /// Whether the VNC window is key. Reading/writing the pasteboard requires it.
    var isWindowKey = false

    private(set) var lastSentText: String?
    private(set) var lastReceivedText: String?
    private var handledChangeCount: Int

    init(pasteboard: any VNCClipboardPasteboard) {
        self.pasteboard = pasteboard
        handledChangeCount = pasteboard.changeCount
    }

    /// Polls the pasteboard once; call roughly every 500 ms while the window exists.
    ///
    /// Returns the text that was offered to the guest, for status reporting.
    @discardableResult
    func poll() -> String? {
        guard isEnabled, isWindowKey else { return nil }
        let changeCount = pasteboard.changeCount
        guard changeCount != handledChangeCount else { return nil }
        handledChangeCount = changeCount
        guard let text = pasteboard.string(), !text.isEmpty else { return nil }
        // A guest reply or our own earlier offer: never bounce it back.
        guard text != lastSentText, text != lastReceivedText else { return nil }
        lastSentText = text
        send?(text)
        return text
    }

    /// Handles guest clipboard text (`.clipboardText`). Returns `true` when the Mac
    /// pasteboard was updated.
    @discardableResult
    func receiveRemoteText(_ text: String) -> Bool {
        guard isEnabled else { return false }
        let previous = lastReceivedText
        lastReceivedText = text
        guard text != previous else { return false }       // duplicate event
        guard text != lastSentText else { return false }   // guest echoed our own offer
        guard isWindowKey else { return false }            // never touch a background pasteboard
        guard pasteboard.string() != text else {
            // Someone else already put this text on the pasteboard; do not rewrite it but
            // remember the change so polling does not offer it back to the guest.
            handledChangeCount = pasteboard.changeCount
            return false
        }
        guard pasteboard.setString(text) else { return false }
        handledChangeCount = pasteboard.changeCount
        return true
    }

    /// Resets per-session state (reconnect, close). The next poll starts from the current
    /// pasteboard contents instead of replaying stale text.
    func reset() {
        lastSentText = nil
        lastReceivedText = nil
        handledChangeCount = pasteboard.changeCount
    }
}
