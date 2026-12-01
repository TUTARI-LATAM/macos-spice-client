import AppKit
import Carbon.HIToolbox
import VNC

/// One RFB key transition produced by ``VNCInputMapping``.
enum VNCKeyStep: Equatable, Sendable {
    case keysym(UInt32, down: Bool)

    var keysym: UInt32 {
        switch self {
        case let .keysym(keysym, _): keysym
        }
    }

    var isDown: Bool {
        switch self {
        case let .keysym(_, down): down
        }
    }
}

/// Pure Mac-event → RFB key mapping used by the VNC console view.
///
/// Keeps the policy decisions out of the AppKit view so hosted tests can assert them
/// without a window: ⌘C/⌘V/⌘X become the guest's Ctrl chords, other Command chords stay
/// local or are forwarded as Super depending on the user's setting, and modifiers map to
/// their X11 keysyms.
enum VNCInputMapping {
    /// X11 keysyms for the modifier state RFB sends.
    enum Keysym {
        static let controlLeft: UInt32 = 0xFFE3
        static let controlRight: UInt32 = 0xFFE4
        static let shiftLeft: UInt32 = 0xFFE1
        static let shiftRight: UInt32 = 0xFFE2
        static let altLeft: UInt32 = 0xFFE9
        static let altRight: UInt32 = 0xFFEA
        static let superLeft: UInt32 = 0xFFEB
        static let superRight: UInt32 = 0xFFEC
    }

    /// Plain ⌘C/⌘V/⌘X (macOS virtual key codes).
    static let editingKeyCodes: Set<UInt16> = [
        UInt16(kVK_ANSI_C), UInt16(kVK_ANSI_V), UInt16(kVK_ANSI_X),
    ]

    /// Command chords macOS or the window keeps for itself (Quit, Close, Hide, Tab,
    /// Space and the Help shortcut). They are never forwarded to the guest.
    static func isReservedCommandChord(keyCode: UInt16, charactersIgnoringModifiers: String?) -> Bool {
        let reserved: Set<UInt16> = [
            UInt16(kVK_ANSI_Q), UInt16(kVK_ANSI_W), UInt16(kVK_ANSI_H),
            UInt16(kVK_Tab), UInt16(kVK_Space),
        ]
        return reserved.contains(keyCode) || charactersIgnoringModifiers == "?"
    }

    /// Whether the event is a plain Command editing chord (⌘C, ⌘V or ⌘X).
    ///
    /// Only a plain Command chord qualifies; Control, Option or Shift variants keep the
    /// normal forwarding path, so the mapping cannot turn arbitrary shortcuts into Ctrl
    /// chords.
    static func isCommandEditingChord(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Bool {
        guard editingKeyCodes.contains(keyCode),
              modifierFlags.contains(.command) else { return false }
        let modifiers = modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .command])
        return modifiers.isEmpty
    }

    /// The guest Ctrl chord for a Mac editing shortcut: the guest sees a clean
    /// Control press/key/release, never the Command (Super) chord.
    ///
    /// On key-down an empty array is returned for a repeating event so holding ⌘C does
    /// not repeatedly paste.
    static func editingChordSteps(keyCode: UInt16, characters: String?,
                                  shift: Bool, isRepeat: Bool) -> [VNCKeyStep] {
        guard !isRepeat,
              let keysym = VNCKeyMapping.controlKeysym(forMacKeyCode: keyCode,
                                                       characters: characters, shift: shift) else {
            return []
        }
        return [
            .keysym(Keysym.controlLeft, down: true),
            .keysym(keysym, down: true),
            .keysym(keysym, down: false),
            .keysym(Keysym.controlLeft, down: false),
        ]
    }

    /// The keysym for a forwarded Command chord: Super is pressed first by the view
    /// (lazily) and the key maps through the normal mac-key mapping.
    static func forwardedCommandKeysym(keyCode: UInt16, characters: String?) -> UInt32? {
        VNCKeyMapping.keysym(forMacKeyCode: keyCode, characters: characters)
    }
}
