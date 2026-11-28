import AppKit
import Carbon.HIToolbox
import SpiceKit
import Testing
@testable import SpiceClient

/// Regression coverage for A01: the guest display must not turn the app's own menu
/// shortcuts into guest keystrokes, and the menu must actually declare the documented
/// chords for a real key press.
@MainActor
struct DisplayKeyEquivalentTests {
    // MARK: Policy

    @Test func menuHandledAppShortcutsNeverReachTheGuest() {
        let policy = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        let chords: [(String, UInt16)] = [
            (",", UInt16(kVK_ANSI_Comma)),          // Settings…
            ("o", UInt16(kVK_ANSI_O)),              // Open Connection File…
            ("0", UInt16(kVK_ANSI_0)),              // Virtual Machines…
            ("f", UInt16(kVK_ANSI_F)),              // Toggle Full Screen (with ⌃)
            ("\u{7F}", UInt16(kVK_Delete)),         // Send Ctrl+Alt+Del (with ⌃⌥)
            ("?", UInt16(kVK_ANSI_Slash)),          // Help (with ⇧)
        ]
        for (characters, keyCode) in chords {
            #expect(policy.route(command: true, keyCode: keyCode,
                                 charactersIgnoringModifiers: characters, menuHandled: true) == .app)
        }
    }

    @Test func commandChordsTheAppDoesNotDeclareStillGoToTheGuest() {
        let policy = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        for (characters, keyCode) in [("c", UInt16(kVK_ANSI_C)), ("v", UInt16(kVK_ANSI_V)),
                                      ("1", UInt16(kVK_ANSI_1)), ("-", UInt16(kVK_ANSI_Minus))] {
            #expect(policy.route(command: true, keyCode: keyCode,
                                 charactersIgnoringModifiers: characters, menuHandled: false) == .guest)
        }
        // A chord only reserved while the menu resolves it is guest input otherwise.
        #expect(policy.route(command: true, keyCode: UInt16(kVK_ANSI_O),
                             charactersIgnoringModifiers: "o", menuHandled: false) == .guest)
    }

    @Test func ctrlAndOptionChordsRemainGuestInput() {
        let policy = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        #expect(policy.route(command: false, keyCode: UInt16(kVK_ANSI_R),
                             charactersIgnoringModifiers: "r", menuHandled: false) == .guest)
        #expect(policy.route(command: false, keyCode: UInt16(kVK_End),
                             charactersIgnoringModifiers: nil, menuHandled: false) == .guest)
    }

    @Test func reservedMacChordsAndDisabledCommandForwardingUseAppKit() {
        let policy = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        for keyCode in [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_Tab, kVK_Space] {
            #expect(policy.route(command: true, keyCode: UInt16(keyCode),
                                 charactersIgnoringModifiers: nil, menuHandled: false) == .appKit)
        }
        #expect(policy.route(command: true, keyCode: UInt16(kVK_ANSI_Slash),
                             charactersIgnoringModifiers: "?", menuHandled: false) == .appKit)
        let disabled = DisplayKeyEquivalentPolicy(sendsCommandToGuest: false)
        #expect(disabled.route(command: true, keyCode: UInt16(kVK_ANSI_C),
                               charactersIgnoringModifiers: "c", menuHandled: false) == .appKit)
    }

    // MARK: App menu declaration

    /// The routing fix relies on the real main menu, so assert the declaration half too:
    /// every chord A01 lists must be present with the characters a real key press sends.
    @Test func appMenuDeclaresTheDocumentedShortcuts() throws {
        let menu = try #require(NSApp.mainMenu)
        let items = Self.allItems(in: menu)
        func declares(_ characters: String, _ modifiers: NSEvent.ModifierFlags) -> Bool {
            items.contains { $0.keyEquivalent == characters && $0.keyEquivalentModifierMask == modifiers }
        }
        #expect(declares(",", [.command]), "Settings… (⌘,)")
        #expect(declares("o", [.command]), "Open Connection File… (⌘O)")
        #expect(declares("0", [.command]), "Virtual Machines… (⌘0)")
        #expect(declares("f", [.control, .command]), "Toggle Full Screen (⌃⌘F)")
        #expect(declares("?", [.command, .shift]), "Help (⇧⌘?)")
        // The physical Delete key sends U+007F; SwiftUI's `.delete` (U+0008) never matched it,
        // which sent a bare Delete to the guest instead of running the menu command.
        #expect(declares("\u{7F}", [.control, .option, .command]),
                "Send Ctrl+Alt+Del (⌃⌥⌘⌫) must match the Delete key")
        #expect(!declares("\u{8}", [.control, .option, .command]),
                "U+0008 can never arrive from the Delete key")
    }

    private static func allItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in
            if let submenu = item.submenu { return allItems(in: submenu) }
            return [item]
        }
    }
}
