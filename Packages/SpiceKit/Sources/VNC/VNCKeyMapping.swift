import Foundation

/// Maps macOS keyboard events to RFB `KeyEvent` X11 keysyms.
///
/// RFB sends X11 keysym values, not macOS virtual keycodes or PC scancodes. The UI's
/// `NSEvent` gives both a virtual keycode (`NSEvent.keyCode`) and the produced
/// `characters`; this mapping uses the character for printable keys (so non-US layouts
/// and composed Unicode keep working) and the keycode for non-printing keys.
///
/// Modifier mapping: Command → `Super_L`/`Super_R`, Option → `Alt_L`/`Alt_R`,
/// Control → `Control_L`/`Control_R`, Shift → `Shift_L`/`Shift_R`. Key repeat should
/// be sent as repeated down events without releases, per the RFB specification.
///
/// This type is pure and can be used from any isolation domain.
public enum VNCKeyMapping {
    // MARK: Public API

    /// Returns the X11 keysym for a macOS key event, or `nil` for keys RFB cannot
    /// represent (for example the Fn key or a dead key with no printable result).
    ///
    /// - Parameters:
    ///   - keyCode: `NSEvent.keyCode` (macOS virtual keycode).
    ///   - characters: `NSEvent.characters`; the first printable Unicode scalar is
    ///     used, which preserves accented characters and non-US layouts.
    public static func keysym(forMacKeyCode keyCode: UInt16, characters: String?) -> UInt32? {
        if let special = specialKeys[keyCode] {
            return special
        }
        if let character = printableKeysym(from: characters) {
            return character
        }
        return fallbackKeys[keyCode]
    }

    /// Keysym for one Unicode scalar: Latin-1 keysyms for U+0020–U+00FF, and the
    /// X11 Unicode keysym form `0x01000000 | code point` above that.
    public static func keysym(forCharacter scalar: Unicode.Scalar) -> UInt32? {
        let value = scalar.value
        if (0x20...0x7E).contains(value) || (0xA0...0xFF).contains(value) {
            return value
        }
        if value >= 0x100 {
            return 0x0100_0000 | value
        }
        return nil
    }

    /// Maps a macOS Command shortcut to the guest keysym for the equivalent
    /// Control chord, matching the SPICE client's ⌘C/⌘V → Ctrl+C/Ctrl+V behaviour.
    ///
    /// The caller sends `Control_L` down, then this key down/up, then `Control_L` up.
    /// Special keys map directly (⌘← → Ctrl+←); printable keys map to their keysym
    /// (⌘C → `0x63`, ⌘Shift+C → `0x43`), using the US fallback table when the event
    /// has no printable character (for example while Control is already held).
    ///
    /// - Parameter shift: whether Shift is part of the shortcut; used only for the
    ///   fallback table so ⌘⇧C becomes Ctrl+Shift+C rather than Ctrl+C.
    public static func controlKeysym(
        forMacKeyCode keyCode: UInt16,
        characters: String?,
        shift: Bool = false
    ) -> UInt32? {
        if let special = specialKeys[keyCode] {
            return special
        }
        if let character = printableKeysym(from: characters) {
            return character
        }
        guard let fallback = fallbackKeys[keyCode] else { return nil }
        if shift, fallback >= 0x61, fallback <= 0x7A {
            return fallback - 0x20
        }
        return fallback
    }

    // MARK: Tables

    private static func printableKeysym(from characters: String?) -> UInt32? {
        guard let characters else { return nil }
        for scalar in characters.unicodeScalars {
            if let keysym = keysym(forCharacter: scalar) {
                return keysym
            }
        }
        return nil
    }

    /// Non-printing keys, modifiers and the keypad, keyed by macOS virtual keycode.
    private static let specialKeys: [UInt16: UInt32] = [
        0x35: 0xFF1B, // Escape
        0x24: 0xFF0D, // Return
        0x30: 0xFF09, // Tab
        0x33: 0xFF08, // Delete (backspace)
        0x75: 0xFFFF, // Forward Delete
        0x7B: 0xFF51, // Left
        0x7C: 0xFF53, // Right
        0x7D: 0xFF54, // Down
        0x7E: 0xFF52, // Up
        0x73: 0xFF50, // Home
        0x77: 0xFF57, // End
        0x74: 0xFF55, // Page Up
        0x79: 0xFF56, // Page Down
        0x72: 0xFF63, // Help / Insert
        0x7A: 0xFFBE, // F1
        0x78: 0xFFBF, // F2
        0x63: 0xFFC0, // F3
        0x76: 0xFFC1, // F4
        0x60: 0xFFC2, // F5
        0x61: 0xFFC3, // F6
        0x62: 0xFFC4, // F7
        0x64: 0xFFC5, // F8
        0x65: 0xFFC6, // F9
        0x6D: 0xFFC7, // F10
        0x67: 0xFFC8, // F11
        0x6F: 0xFFC9, // F12
        0x69: 0xFFCA, // F13
        0x6B: 0xFFCB, // F14
        0x71: 0xFFCC, // F15
        0x6A: 0xFFCD, // F16
        0x40: 0xFFCE, // F17
        0x4F: 0xFFCF, // F18
        0x50: 0xFFD0, // F19
        0x5A: 0xFFD1, // F20

        0x38: 0xFFE1, // Shift (left)
        0x3C: 0xFFE2, // Shift (right)
        0x3B: 0xFFE3, // Control (left)
        0x3E: 0xFFE4, // Control (right)
        0x3A: 0xFFE9, // Option / Alt (left)
        0x3D: 0xFFEA, // Option / Alt (right)
        0x37: 0xFFEB, // Command → Super_L
        0x36: 0xFFEC, // Right Command → Super_R
        0x39: 0xFFE5, // Caps Lock

        0x52: 0xFFB0, // Keypad 0
        0x53: 0xFFB1, // Keypad 1
        0x54: 0xFFB2, // Keypad 2
        0x55: 0xFFB3, // Keypad 3
        0x56: 0xFFB4, // Keypad 4
        0x57: 0xFFB5, // Keypad 5
        0x58: 0xFFB6, // Keypad 6
        0x59: 0xFFB7, // Keypad 7
        0x5B: 0xFFB8, // Keypad 8
        0x5C: 0xFFB9, // Keypad 9
        0x41: 0xFFAE, // Keypad Decimal
        0x43: 0xFFAA, // Keypad Multiply
        0x45: 0xFFAB, // Keypad Add
        0x47: 0xFF7F, // Keypad Clear → Num Lock
        0x4B: 0xFFAF, // Keypad Divide
        0x4C: 0xFF8D, // Keypad Enter
        0x4E: 0xFFAD, // Keypad Subtract
        0x51: 0xFFBD, // Keypad Equal
    ]

    /// Unshifted US-layout fallback used when the event has no printable character.
    private static let fallbackKeys: [UInt16: UInt32] = [
        0x00: 0x61, // a
        0x0B: 0x62, // b
        0x08: 0x63, // c
        0x02: 0x64, // d
        0x0E: 0x65, // e
        0x03: 0x66, // f
        0x05: 0x67, // g
        0x04: 0x68, // h
        0x22: 0x69, // i
        0x26: 0x6A, // j
        0x28: 0x6B, // k
        0x25: 0x6C, // l
        0x2E: 0x6D, // m
        0x2D: 0x6E, // n
        0x1F: 0x6F, // o
        0x23: 0x70, // p
        0x0C: 0x71, // q
        0x0F: 0x72, // r
        0x01: 0x73, // s
        0x11: 0x74, // t
        0x20: 0x75, // u
        0x09: 0x76, // v
        0x0D: 0x77, // w
        0x07: 0x78, // x
        0x10: 0x79, // y
        0x06: 0x7A, // z

        0x1D: 0x30, // 0
        0x12: 0x31, // 1
        0x13: 0x32, // 2
        0x14: 0x33, // 3
        0x15: 0x34, // 4
        0x17: 0x35, // 5
        0x16: 0x36, // 6
        0x1A: 0x37, // 7
        0x1C: 0x38, // 8
        0x19: 0x39, // 9

        0x18: 0x3D, // =
        0x1B: 0x2D, // -
        0x1E: 0x5D, // ]
        0x21: 0x5B, // [
        0x27: 0x27, // '
        0x29: 0x3B, // ;
        0x2A: 0x5C, // backslash
        0x2B: 0x2C, // ,
        0x2C: 0x2F, // /
        0x2F: 0x2E, // .
        0x32: 0x60, // `
        0x31: 0x20, // space
        0x0A: 0xA7, // § / ± on the ISO key
    ]
}
