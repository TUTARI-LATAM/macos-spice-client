import AppKit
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

    /// User setting: send plain ⌘C/⌘V/⌘X as the guest's Ctrl+C/V/X.
    ///
    /// Windows and Linux guests paste with Control, so a Mac user whose Command key is
    /// forwarded as Super cannot paste with ⌘V unless this is on. The app's General default is
    /// on (⌘V pastes in Windows/Linux; Cmd+V only in a macOS guest), and this value is a pure
    /// input policy whose own default stays off, so callers must pass the user's setting
    /// explicitly. It only covers those three plain Command chords; every other Command chord
    /// and every app/reserved chord keeps the existing behaviour (A01). While it is on, the
    /// Command key's Super press is withheld until a non-mapped Command chord needs it, so a
    /// mapped chord is a clean Ctrl chord with no bare Windows-key tap before it (QA3-01).
    var mapsCommandEditingToControl = false

    /// Guest scancodes for the opt-in editing chords (physical macOS key codes). The guest's
    /// own keyboard layout decides which letter the scancode produces, as everywhere else.
    private static let commandEditingScancodes: [UInt16: UInt16] = [
        UInt16(kVK_ANSI_C): 0x2E,
        UInt16(kVK_ANSI_V): 0x2F,
        UInt16(kVK_ANSI_X): 0x2D,
    ]

    /// Guest Control scancode (left Ctrl, set 1).
    static let controlScancode: UInt16 = 0x1D

    /// Whether a plain Command chord is a text-editing shortcut (⌘C/⌘V/⌘X).
    ///
    /// While the remote display is first responder no text control can receive these, so they
    /// are guest input even though macOS apps usually declare them in the Edit menu (A01). The
    /// caller must not probe/perform that menu action for them: doing so would swallow the copy
    /// and paste the guest needs.
    static func isEditingChord(keyCode: UInt16) -> Bool {
        commandEditingScancodes[keyCode] != nil
    }

    /// Whether the caller may ask the live main menu about this chord (A01). Editing chords are
    /// never probed; whole Command forwarding being off already defers to AppKit earlier.
    func probesMenu(command: Bool, keyCode: UInt16) -> Bool {
        command && sendsCommandToGuest && !Self.isEditingChord(keyCode: keyCode)
    }

    /// The guest scancode for an opt-in editing chord, or `nil` to use the normal route.
    ///
    /// Only a plain Command chord qualifies: Control/Option/Shift variants and every other key
    /// keep the existing Super forwarding, so this cannot turn arbitrary shortcuts into
    /// Control chords.
    func commandEditingScancode(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> UInt16? {
        // This is an explicit user choice for Mac-style paste in the guest, so it still
        // applies when general Command forwarding is off. Without this, turning off Super
        // forwarding silently makes ⌘V stop pasting in a Linux/Windows guest.
        guard mapsCommandEditingToControl else { return nil }
        let modifiers = modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        guard modifiers == .command else { return nil }
        return Self.commandEditingScancodes[keyCode]
    }

    /// One guest key transition of a synthetic chord.
    enum GuestKeyStep: Equatable, Sendable {
        case down(UInt16)
        case up(UInt16)
    }

    /// Guest input for one opt-in ⌘C/⌘V/⌘X chord.
    ///
    /// - Parameter superScancode: The Command scancode currently held on the guest wire, if
    ///   any. Lazy mode normally leaves this `nil` (Super is never pressed for a mapped chord,
    ///   so the guest sees no bare Windows-key tap). It is non-nil only when mapping was
    ///   enabled while Command was held or a non-mapped chord already sent Super; then Super
    ///   is released for the chord and re-armed to be pressed lazily again.
    static func controlChordSteps(scancode: UInt16, superScancode: UInt16?) -> [GuestKeyStep] {
        var steps: [GuestKeyStep] = []
        if let superScancode { steps.append(.up(superScancode)) }
        steps.append(.down(controlScancode))
        steps.append(.down(scancode))
        steps.append(.up(scancode))
        steps.append(.up(controlScancode))
        return steps
    }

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
        // The explicit ⌘C/⌘V/⌘X→Ctrl mapping wins even when general Command forwarding is
        // off; otherwise the user's Mac paste shortcut would be swallowed by AppKit.
        if mapsCommandEditingToControl, Self.isEditingChord(keyCode: keyCode) { return false }
        guard sendsCommandToGuest else { return true }
        return isReservedCommandChord(keyCode: keyCode, charactersIgnoringModifiers: charactersIgnoringModifiers)
    }

    /// Classifies the event. Reserved chords win over `menuHandled`: even if a menu item could
    /// resolve Help, the display returns it to AppKit instead of performing it here.
    ///
    /// Editing chords (⌘C/⌘V/⌘X) also win over `menuHandled`: the display view being first
    /// responder means the app's Edit menu action is not a useful session command, and letting
    /// it run would swallow guest copy/paste.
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
        if mapsCommandEditingToControl, Self.isEditingChord(keyCode: keyCode) { return .guest }
        guard sendsCommandToGuest else { return .appKit }
        if isReservedCommandChord(keyCode: keyCode, charactersIgnoringModifiers: charactersIgnoringModifiers) {
            return .appKit
        }
        if Self.isEditingChord(keyCode: keyCode) { return .guest }
        return menuHandled ? .app : .guest
    }
}
