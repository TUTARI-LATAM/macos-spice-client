import Carbon.HIToolbox

/// What the guest display does with a key-down event AppKit routed to it while the display
/// was the window's first responder.
enum DisplayKeyRoute: Equatable, Sendable {
    /// The app owns the chord (it was performed by the main menu, or macOS reserves it):
    /// never send it to the guest.
    case app
    /// Ctrl/Option chords, and Command chords the app does not declare, are guest input.
    case guest
    /// Command forwarding is disabled for this session: hand the event back to AppKit.
    case appKit
}

/// Decides whether a key-down event belongs to the Mac or to the guest (A01).
///
/// `RemoteDisplayView` cannot forward every Command chord blindly: the app declares its own
/// key equivalents (Settings, Open Connection File, Virtual Machines, full screen, secure
/// attention, Help) and macOS reserves others. The caller asks the live main menu whether it
/// performed the event and passes the answer in as `menuHandled`, so this policy never has to
/// duplicate the menu's key-equivalent list (and cannot drift from it when commands change).
struct DisplayKeyEquivalentPolicy: Equatable, Sendable {
    /// Command chords the app owns even when AppKit cannot run a menu item for them at this
    /// moment: Quit, Close, Hide, Tab and Space.
    static let reservedCommandKeyCodes: Set<UInt16> = [
        UInt16(kVK_ANSI_Q), UInt16(kVK_ANSI_W), UInt16(kVK_ANSI_H), UInt16(kVK_Tab), UInt16(kVK_Space),
    ]

    /// The user's setting: forward Command chords to the guest as the Windows/Super key.
    var sendsCommandToGuest: Bool

    /// Classifies the event.
    ///
    /// - Parameters:
    ///   - command: The event carries the Command modifier.
    ///   - keyCode: The event's virtual key code.
    ///   - charactersIgnoringModifiers: The event's characters without modifiers.
    ///   - menuHandled: `NSApp.mainMenu?.performKeyEquivalent(with:)` performed the app
    ///     command for this event.
    func route(command: Bool, keyCode: UInt16, charactersIgnoringModifiers: String?,
               menuHandled: Bool) -> DisplayKeyRoute {
        guard command else {
            // Ctrl/Option combinations go to the guest, not to the menu bar.
            return .guest
        }
        guard sendsCommandToGuest else { return .appKit }
        if menuHandled { return .app }
        // Help's ⇧⌘? stays local even if no menu item currently resolves it.
        if Self.reservedCommandKeyCodes.contains(keyCode) || charactersIgnoringModifiers == "?" {
            return .appKit
        }
        return .guest
    }
}
