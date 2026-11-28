import Carbon.HIToolbox

/// What the guest display does with a key-down event AppKit routed to it while the display
/// was the window's first responder.
enum DisplayKeyRoute: Equatable, Sendable {
    /// The live main menu performed the app command for this chord: never send it to the
    /// guest.
    case app
    /// Ctrl/Option chords, and Command chords the app does not declare, are guest input.
    case guest
    /// Hand the event back to AppKit without probing the menu.
    case appKit
}

/// Decides whether a key-down event belongs to the Mac or to the guest (A01).
///
/// In an active app the key window's `performKeyEquivalent` chain runs before the main menu,
/// so `RemoteDisplayView` is the first place a Command chord can be intercepted. It must not
/// forward the app's own shortcuts blindly: the app declares key equivalents (Settings, Open
/// Connection File, Virtual Machines, full screen, secure attention, Help) and macOS reserves
/// others. The caller asks the live main menu whether it performed the event and passes the
/// answer in as `menuHandled`, so this policy never duplicates the menu's key-equivalent list
/// and cannot drift from it when commands change.
///
/// Reserved chords (⌘Q/W/H/Tab/Space and the Help shortcut ⇧⌘?) are different: they are never
/// probed in the menu. Help is deliberately kept local by `ClientHelpShortcut`'s event
/// monitor (AGENTS.md §13), and the view must return `false` for it so that contract — and
/// `ClientHelpTests` — keep working. Returning `false` also lets AppKit offer the event to the
/// menu normally.
struct DisplayKeyEquivalentPolicy: Equatable, Sendable {
    /// Command chords that stay with macOS or the window even when the app menu has no
    /// (enabled) item for them: Quit, Close, Hide, Tab and Space.
    static let reservedCommandKeyCodes: Set<UInt16> = [
        UInt16(kVK_ANSI_Q), UInt16(kVK_ANSI_W), UInt16(kVK_ANSI_H), UInt16(kVK_Tab), UInt16(kVK_Space),
    ]

    /// The user's setting: forward Command chords to the guest as the Windows/Super key.
    var sendsCommandToGuest: Bool

    /// Whether the chord is macOS/window-reserved, or the Help shortcut that is kept local.
    func isReservedCommandChord(keyCode: UInt16, charactersIgnoringModifiers: String?) -> Bool {
        Self.reservedCommandKeyCodes.contains(keyCode) || charactersIgnoringModifiers == "?"
    }

    /// Whether the event must go straight back to AppKit: command forwarding is disabled, or
    /// the chord is reserved. In both cases the main menu must not be probed (the Help
    /// shortcut is consumed by a local event monitor before the menu would see it).
    func defersToAppKitBeforeMenu(command: Bool, keyCode: UInt16,
                                  charactersIgnoringModifiers: String?) -> Bool {
        guard command else { return false }
        guard sendsCommandToGuest else { return true }
        return isReservedCommandChord(keyCode: keyCode, charactersIgnoringModifiers: charactersIgnoringModifiers)
    }

    /// Classifies the event. Reserved chords win over `menuHandled`: even if a menu item could
    /// resolve Help, the display returns it to AppKit instead of performing it here.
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
        if isReservedCommandChord(keyCode: keyCode, charactersIgnoringModifiers: charactersIgnoringModifiers) {
            return .appKit
        }
        return menuHandled ? .app : .guest
    }
}
