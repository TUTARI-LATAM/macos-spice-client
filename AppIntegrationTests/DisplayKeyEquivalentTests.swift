import AppKit
import Carbon.HIToolbox
import SpiceKit
import Testing
@testable import SpiceClient

/// Regression coverage for A01: the guest display must not turn the app's own menu
/// shortcuts into guest keystrokes, while reserved chords and Help keep their pre-existing
/// AppKit contract.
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
        // A declared chord that the live menu did not perform stays guest input.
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

    /// Mirrors `ClientHelpTests.helpShortcutStaysLocalWhileOtherCommandKeysCanReachGuest`:
    /// the view must return the Help chord to AppKit without probing/performing the Help
    /// menu item, even though the app declares it. `ClientHelpShortcut`'s local event
    /// monitor owns that shortcut (AGENTS.md §13).
    @Test func helpShortcutIsNeverProbedInTheMenu() {
        let policy = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        let helpKeyCode = UInt16(kVK_ANSI_Slash)
        #expect(policy.defersToAppKitBeforeMenu(command: true, keyCode: helpKeyCode,
                                                charactersIgnoringModifiers: "?"))
        #expect(policy.route(command: true, keyCode: helpKeyCode,
                             charactersIgnoringModifiers: "?", menuHandled: true) == .appKit)

        // Declared, non-reserved app chords are probed — that is the A01 fix.
        #expect(!policy.defersToAppKitBeforeMenu(command: true, keyCode: UInt16(kVK_ANSI_O),
                                                 charactersIgnoringModifiers: "o"))
        #expect(!policy.defersToAppKitBeforeMenu(command: true, keyCode: UInt16(kVK_Delete),
                                                 charactersIgnoringModifiers: "\u{7F}"))
        // Ctrl/Option chords are never probed; they are guest input.
        #expect(!policy.defersToAppKitBeforeMenu(command: false, keyCode: UInt16(kVK_ANSI_R),
                                                 charactersIgnoringModifiers: "r"))
        // Disabling Command forwarding also defers to AppKit before any probe.
        let disabled = DisplayKeyEquivalentPolicy(sendsCommandToGuest: false)
        #expect(disabled.defersToAppKitBeforeMenu(command: true, keyCode: UInt16(kVK_ANSI_O),
                                                  charactersIgnoringModifiers: "o"))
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

    /// Session/View/Help expose the toolbar quick actions and the clipboard toggle, so every
    /// action is reachable from the menu bar with the pointer inside the guest.
    @Test func menusExposeSessionQuickActionsAndClipboardCommands() throws {
        let menu = try #require(NSApp.mainMenu)
        let session = try #require(menu.item(withTitle: "Session")?.submenu)
        let sessionTitles = session.items.map(\.title)
        for title in ["Send Ctrl+Alt+Del", "Release Mouse & Keyboard",
                      "Resize Guest to Window", "Toggle Full Screen"] {
            #expect(sessionTitles.contains(title), "Session menu is missing \(title)")
        }
        let clipboard = try #require(session.items.first { $0.title == "Clipboard Sharing in This Session" }?.submenu)
        #expect(clipboard.items.map(\.title) == ["Turn On", "Turn Off"])

        // The otherwise-empty View menu offers the two view-related session commands. They
        // deliberately carry no key equivalent: Session keeps the documented shortcuts.
        let view = try #require(menu.item(withTitle: "View")?.submenu)
        for title in ["Resize Guest to Window", "Toggle Full Screen"] {
            let item = try #require(view.items.first { $0.title == title }, "View menu is missing \(title)")
            #expect(item.keyEquivalent.isEmpty, "\(title) must not duplicate a Session shortcut")
            #expect(item.isEnabled)
        }

        let help = try #require(menu.item(withTitle: "Help")?.submenu)
        let helpTitles = help.items.map(\.title)
        #expect(helpTitles.contains("Show Clipboard Sharing Notice"))
        #expect(helpTitles.contains("Clipboard & Files Help"))
    }

    private static func allItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in
            if let submenu = item.submenu { return allItems(in: submenu) }
            return [item]
        }
    }
}
