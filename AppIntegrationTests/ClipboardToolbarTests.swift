import AppKit
import Carbon.HIToolbox
import Foundation
import SpiceKit
import Testing
@testable import SpiceClient

/// The session Clipboard toolbar item, the opt-in editing-key mapping and the live
/// availability state behind them. These are hosted tests: no guest is required because the
/// guest agent is simulated through `SessionEvent`s and the key policy is a pure value type.
@MainActor
struct ClipboardToolbarTests {
    // MARK: Toolbar state

    @Test func stateExplainsWhySharingCannotBeEnabled() throws {
        let unsupported = ClipboardToolbarState(connected: true, agentConnected: true,
                                                available: false, sharingEnabled: false)
        #expect(!unsupported.canToggleSharing)
        #expect(!unsupported.isActive)
        #expect(try #require(unsupported.availabilityNote).contains("spice-vdagent"))
        #expect(unsupported.accessibilityValue.localizedCaseInsensitiveContains("does not support"))

        // No agent at all still names spice-vdagent, but is not described as an update problem.
        let missing = ClipboardToolbarState(connected: true, agentConnected: false,
                                            available: false, sharingEnabled: false)
        #expect(try #require(missing.availabilityNote).contains("spice-vdagent"))
        #expect(!missing.help.isEmpty)

        // While connecting the item is shown but cannot be used yet.
        let connecting = ClipboardToolbarState(connected: false, agentConnected: false,
                                               available: false, sharingEnabled: false)
        #expect(!connecting.canToggleSharing)
        #expect(connecting.availabilityNote == nil)
        #expect(connecting.accessibilityValue == "Not connected")
    }

    @Test func stateReflectsAvailabilityAndTheSessionPreference() {
        let off = ClipboardToolbarState(connected: true, agentConnected: true,
                                        available: true, sharingEnabled: false)
        #expect(off.canToggleSharing)
        #expect(!off.isActive)
        #expect(off.symbol == "doc.on.clipboard")
        #expect(off.accessibilityValue == "Off")
        #expect(off.availabilityNote == nil)

        let on = ClipboardToolbarState(connected: true, agentConnected: true,
                                       available: true, sharingEnabled: true)
        #expect(on.isActive)
        #expect(on.symbol == "doc.on.clipboard.fill")
        #expect(on.accessibilityValue == "On")
        #expect(on.help.contains("clipboard"))
        #expect(ClipboardToolbarState.pasteHint.contains("Ctrl+V"))
        #expect(ClipboardToolbarState.pasteHint.contains("Cmd+V only if the guest uses macOS"))
    }

    // MARK: Session state is live

    @Test func sessionPublishesClipboardAvailabilityFromAgentEvents() {
        let controller = SessionController(profile: ConnectionProfile(host: "clipboard.example.invalid"),
                                           settings: isolatedSettings())
        defer { controller.stop() }
        #expect(!controller.clipboardAvailable)
        #expect(!controller.agentConnected)

        controller.handle(.agentConnected(true))
        controller.handle(.clipboardAvailable(true))
        #expect(controller.agentConnected)
        #expect(controller.clipboardAvailable)

        controller.handle(.clipboardAvailable(false))
        controller.handle(.agentConnected(false))
        #expect(!controller.clipboardAvailable)
        #expect(!controller.agentConnected)
    }

    // MARK: Opt-in editing mapping

    @Test func commandEditingMappingIsOffByDefault() {
        let settings = isolatedSettings()
        #expect(!settings.shareClipboard, "Clipboard sharing stays opt-in")
        #expect(!settings.mapCommandEditingToControl, "The ⌘C/⌘V/⌘X mapping must be opt-in")
    }

    @Test func mappingOnlyCoversPlainCommandEditingChords() {
        let enabled = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true, mapsCommandEditingToControl: true)
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_C), modifierFlags: .command) == 0x2E)
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_V), modifierFlags: .command) == 0x2F)
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_X), modifierFlags: .command) == 0x2D)
        // Caps Lock is not an editing modifier and must not defeat the mapping.
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_C),
                                               modifierFlags: [.command, .capsLock]) == 0x2E)
        // Any other modifier keeps the normal Super forwarding.
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_V),
                                               modifierFlags: [.command, .shift]) == nil)
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_C),
                                               modifierFlags: [.command, .option]) == nil)
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_X),
                                               modifierFlags: [.control, .command]) == nil)
        // Only C/V/X are edited; other Command chords stay Super keys.
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_A), modifierFlags: .command) == nil)
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_1), modifierFlags: .command) == nil)
        // Control chords themselves were already guest input and are untouched.
        #expect(enabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_C), modifierFlags: .control) == nil)
    }

    @Test func mappingRequiresCommandForwardingAndIsNotAppliedByDefault() {
        let off = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        #expect(off.commandEditingScancode(keyCode: UInt16(kVK_ANSI_V), modifierFlags: .command) == nil)
        let disabled = DisplayKeyEquivalentPolicy(sendsCommandToGuest: false, mapsCommandEditingToControl: true)
        #expect(disabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_V), modifierFlags: .command) == nil)
    }

    @Test func mappedChordReleasesSuperAndNeverRestoresItImmediately() {
        // The Command Super press is released for the chord and stays suspended; restoring it
        // here would turn a Command release into a bare Super tap in the guest.
        #expect(DisplayKeyEquivalentPolicy.controlChordSteps(scancode: 0x2F, superScancode: 0x15B)
                == [.up(0x15B), .down(0x1D), .down(0x2F), .up(0x2F), .up(0x1D)])
        // No Super on the wire (e.g. Command forwarding was off when it was pressed).
        #expect(DisplayKeyEquivalentPolicy.controlChordSteps(scancode: 0x2E, superScancode: nil)
                == [.down(0x1D), .down(0x2E), .up(0x2E), .up(0x1D)])
    }

    @Test func editingChordsAreNeverSwallowedByTheAppMenu() {
        // SwiftUI declares ⌘C/⌘V/⌘X in the default Edit menu. While the display view is first
        // responder that action is not a session command: the chords must reach the guest, and
        // the view must not even probe the menu (probing can perform Copy/Paste).
        let policy = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        for keyCode in [kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X] {
            #expect(policy.route(command: true, keyCode: UInt16(keyCode),
                                 charactersIgnoringModifiers: nil, menuHandled: true) == .guest)
            #expect(!policy.probesMenu(command: true, keyCode: UInt16(keyCode)))
        }
        // Every other declared app chord keeps the A01 behaviour.
        #expect(policy.route(command: true, keyCode: UInt16(kVK_ANSI_O),
                             charactersIgnoringModifiers: "o", menuHandled: true) == .app)
        #expect(policy.probesMenu(command: true, keyCode: UInt16(kVK_ANSI_O)))
        #expect(!policy.probesMenu(command: false, keyCode: UInt16(kVK_ANSI_C)))
        // With Command forwarding off everything stays with AppKit, editing chords included.
        let disabled = DisplayKeyEquivalentPolicy(sendsCommandToGuest: false)
        #expect(disabled.route(command: true, keyCode: UInt16(kVK_ANSI_V),
                               charactersIgnoringModifiers: "v", menuHandled: false) == .appKit)
        #expect(!disabled.probesMenu(command: true, keyCode: UInt16(kVK_ANSI_V)))
    }

    @Test func mappingDoesNotChangeA01Routing() {
        // App/reserved chords are still decided before any mapping: the opt-in mapping only
        // applies to the `.guest` route, never to `.app` or `.appKit`.
        let policy = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true, mapsCommandEditingToControl: true)
        #expect(policy.route(command: true, keyCode: UInt16(kVK_ANSI_Comma),
                             charactersIgnoringModifiers: ",", menuHandled: true) == .app)
        #expect(policy.route(command: true, keyCode: UInt16(kVK_ANSI_Q),
                             charactersIgnoringModifiers: "q", menuHandled: false) == .appKit)
        #expect(policy.route(command: true, keyCode: UInt16(kVK_ANSI_V),
                             charactersIgnoringModifiers: "v", menuHandled: false) == .guest)
        #expect(DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
            .route(command: true, keyCode: UInt16(kVK_ANSI_C),
                   charactersIgnoringModifiers: "c", menuHandled: false) == .guest)
        #expect(DisplayKeyEquivalentPolicy(sendsCommandToGuest: false, mapsCommandEditingToControl: true)
            .route(command: true, keyCode: UInt16(kVK_ANSI_C),
                   charactersIgnoringModifiers: "c", menuHandled: false) == .appKit)
    }

    // MARK: View-level keyboard routing

    @Test func commandEditingMappingSendsCtrlChordAndNeverABareSuperTap() throws {
        let (window, view, delegate) = try makeView(mapsCommandEditing: true)
        defer { window.close() }
        view.flagsChanged(with: try modifierEvent(Self.commandDownFlags, keyCode: kVK_Command, window: window))
        delegate.events.removeAll()

        #expect(view.performKeyEquivalent(with: try keyEvent([.command], characters: "c",
                                                              keyCode: kVK_ANSI_C, window: window)))
        view.flagsChanged(with: try modifierEvent([], keyCode: kVK_Command, window: window))

        // Super is released for the chord, Ctrl+C is complete, and releasing Command sends no
        // restored Super tap (which would open the Windows Start menu / desktop overview).
        #expect(delegate.events == [
            .keyUp(0x15B), .keyDown(0x1D), .keyDown(0x2E), .keyUp(0x2E), .keyUp(0x1D),
        ])
    }

    @Test func superIsRestoredLazilyForTheNextNonMappedCommandChord() throws {
        let (window, view, delegate) = try makeView(mapsCommandEditing: true)
        defer { window.close() }
        view.flagsChanged(with: try modifierEvent(Self.commandDownFlags, keyCode: kVK_Command, window: window))
        delegate.events.removeAll()
        #expect(view.performKeyEquivalent(with: try keyEvent([.command], characters: "v",
                                                              keyCode: kVK_ANSI_V, window: window)))
        // ⌘⇧V is not an editing chord: the suspended Super press is restored first.
        #expect(view.performKeyEquivalent(with: try keyEvent([.command, .shift], characters: "V",
                                                              keyCode: kVK_ANSI_V, window: window)))
        #expect(delegate.events == [
            .keyUp(0x15B), .keyDown(0x1D), .keyDown(0x2F), .keyUp(0x2F), .keyUp(0x1D),
            .keyDown(0x15B), .keyDown(0x2F),
        ])
    }

    @Test func defaultMappingKeepsSuperEditingChords() throws {
        let (window, view, delegate) = try makeView(mapsCommandEditing: false)
        defer { window.close() }
        view.flagsChanged(with: try modifierEvent(Self.commandDownFlags, keyCode: kVK_Command, window: window))
        delegate.events.removeAll()
        #expect(view.performKeyEquivalent(with: try keyEvent([.command], characters: "v",
                                                              keyCode: kVK_ANSI_V, window: window)))
        // The default path is unchanged: Super is held, V is forwarded as Super+V.
        #expect(delegate.events == [.keyDown(0x2F)])
    }

    // MARK: Helpers

    /// Real key events carry the device-dependent left-Command bit (IOKit
    /// `NX_DEVICELCMDKEYMASK`); `flagsChanged` uses it to tell a press from a release.
    private static let commandDownFlags = NSEvent.ModifierFlags(
        rawValue: NSEvent.ModifierFlags.command.rawValue | 0x0000_0008)

    private func makeView(mapsCommandEditing: Bool)
        throws -> (NSWindow, RemoteDisplayView, RecordingDelegate) {
        let view = RemoteDisplayView(renderer: try MetalRenderer())
        let delegate = RecordingDelegate()
        view.delegate = delegate
        view.mapsCommandEditingToControl = mapsCommandEditing
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        #expect(window.makeFirstResponder(view))
        return (window, view, delegate)
    }

    private func keyEvent(_ flags: NSEvent.ModifierFlags, characters: String, keyCode: Int,
                          window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters.lowercased(), isARepeat: false,
            keyCode: UInt16(keyCode)))
    }

    private func modifierEvent(_ flags: NSEvent.ModifierFlags, keyCode: Int,
                               window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "",
            charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(keyCode)))
    }

    private func isolatedSettings() -> AppSettings {
        let suite = "clipboard-toolbar-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults, persistChanges: false)
    }
}

/// Records guest input emitted by `RemoteDisplayView` for the mapping tests.
@MainActor
private final class RecordingDelegate: RemoteDisplayViewDelegate {
    var events: [InputEvent] = []

    func displayView(_ view: RemoteDisplayView, send event: InputEvent) { events.append(event) }
    func displayView(_ view: RemoteDisplayView, perform action: HotkeyAction) {}
    func displayView(_ view: RemoteDisplayView, didResizeTo pixelSize: CGSize) {}
    func displayView(_ view: RemoteDisplayView, didDropFiles urls: [URL]) {}
}
