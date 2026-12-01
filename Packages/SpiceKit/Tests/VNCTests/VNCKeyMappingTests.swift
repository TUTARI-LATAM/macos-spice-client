import Foundation
import Testing
@testable import VNC

@Suite("X11 keysym mapping")
struct VNCKeyMappingTests {
    @Test("printable ASCII comes from the produced characters")
    func printableASCII() {
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x08, characters: "c") == 0x63)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x00, characters: "a") == 0x61)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x31, characters: " ") == 0x20)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x12, characters: "1") == 0x31)
    }

    @Test("accented Latin-1 characters map to their Latin-1 keysyms")
    func accents() {
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x0E, characters: "é") == 0xE9)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x2D, characters: "ñ") == 0xF1)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x0C, characters: "¿") == 0xBF)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x00, characters: "á") == 0xE1)
    }

    @Test("Unicode above Latin-1 uses the 0x01000000 keysym form")
    func unicodeKeysyms() {
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x00, characters: "😀") == 0x0101_F600)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x00, characters: "→") == 0x0100_2192)
        #expect(VNCKeyMapping.keysym(forCharacter: "😀") == 0x0101_F600)
        #expect(VNCKeyMapping.keysym(forCharacter: "é") == 0xE9)
        #expect(VNCKeyMapping.keysym(forCharacter: "\u{03}") == nil)
    }

    @Test("non-printing keys map by macOS virtual keycode")
    func specialKeys() {
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x24, characters: "\r") == 0xFF0D) // Return
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x30, characters: "\t") == 0xFF09) // Tab
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x35, characters: "\u{1B}") == 0xFF1B) // Escape
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x33, characters: nil) == 0xFF08) // Backspace
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x75, characters: nil) == 0xFFFF) // Forward Delete
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x7B, characters: nil) == 0xFF51) // Left
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x7E, characters: nil) == 0xFF52) // Up
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x7C, characters: nil) == 0xFF53) // Right
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x7D, characters: nil) == 0xFF54) // Down
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x73, characters: nil) == 0xFF50) // Home
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x77, characters: nil) == 0xFF57) // End
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x74, characters: nil) == 0xFF55) // Page Up
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x79, characters: nil) == 0xFF56) // Page Down
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x72, characters: nil) == 0xFF63) // Insert
    }

    @Test("function keys F1–F12")
    func functionKeys() {
        let keyCodes: [UInt16] = [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]
        for (index, keyCode) in keyCodes.enumerated() {
            #expect(VNCKeyMapping.keysym(forMacKeyCode: keyCode, characters: nil) == UInt32(0xFFBE + index))
        }
    }

    @Test("modifiers map to X11 modifier keysyms")
    func modifiers() {
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x38, characters: nil) == 0xFFE1) // Shift_L
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x3C, characters: nil) == 0xFFE2) // Shift_R
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x3B, characters: nil) == 0xFFE3) // Control_L
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x3E, characters: nil) == 0xFFE4) // Control_R
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x3A, characters: nil) == 0xFFE9) // Alt_L
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x3D, characters: nil) == 0xFFEA) // Alt_R
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x37, characters: nil) == 0xFFEB) // Super_L
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x36, characters: nil) == 0xFFEC) // Super_R
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x39, characters: nil) == 0xFFE5) // Caps Lock
    }

    @Test("keypad maps to X11 keypad keysyms")
    func keypad() {
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x52, characters: "0") == 0xFFB0)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x5C, characters: "9") == 0xFFB9)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x4C, characters: "\r") == 0xFF8D)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x41, characters: ".") == 0xFFAE)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x4B, characters: "/") == 0xFFAF)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x43, characters: "*") == 0xFFAA)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x45, characters: "+") == 0xFFAB)
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x4E, characters: "-") == 0xFFAD)
    }

    @Test("falls back to the US layout when the event has no printable character")
    func fallback() {
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x08, characters: nil) == 0x63) // c
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x08, characters: "\u{03}") == 0x63) // Ctrl+C
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x32, characters: nil) == 0x60) // `
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x1D, characters: nil) == 0x30) // 0
        #expect(VNCKeyMapping.keysym(forMacKeyCode: 0x3F, characters: nil) == nil) // Fn
    }

    @Test("Command shortcuts map to the equivalent Control chord keysyms")
    func commandToControl() {
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x08, characters: "c") == 0x63) // ⌘C → Ctrl+C
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x09, characters: "v") == 0x76) // ⌘V → Ctrl+V
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x07, characters: "x") == 0x78) // ⌘X → Ctrl+X
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x08, characters: "C") == 0x43) // ⌘⇧C
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x08, characters: nil, shift: false) == 0x63)
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x08, characters: nil, shift: true) == 0x43)
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x7B, characters: nil) == 0xFF51) // ⌘← → Ctrl+←
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x33, characters: nil) == 0xFF08)
        #expect(VNCKeyMapping.controlKeysym(forMacKeyCode: 0x3F, characters: nil) == nil)
    }
}
