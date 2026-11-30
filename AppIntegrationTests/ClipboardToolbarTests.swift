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

    // MARK: Factory defaults

    @Test func factoryDefaultsEnableSharingAndEditingMapping() throws {
        let settings = isolatedSettings()
        #expect(settings.shareClipboard, "Clipboard sharing is on for new installs")
        #expect(settings.mapCommandEditingToControl,
                "⌘C/⌘V/⌘X map to the guest's Ctrl chords for new installs")
        // The registered defaults describe a brand-new install; an explicit persisted choice
        // still wins, so existing users can keep sharing (or the mapping) off.
        let suite = "clipboard-toolbar-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "shareClipboard")
        defaults.set(false, forKey: "mapCommandEditingToControl")
        let optedOut = AppSettings(defaults: defaults)
        #expect(!optedOut.shareClipboard)
        #expect(!optedOut.mapCommandEditingToControl)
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

    @Test func mappingRequiresCommandForwardingAndThePolicyFlag() {
        // `DisplayKeyEquivalentPolicy` is a pure input policy: its own default stays off, and
        // `RemoteDisplayView` receives the user's (on-by-default) General setting explicitly.
        let off = DisplayKeyEquivalentPolicy(sendsCommandToGuest: true)
        #expect(off.commandEditingScancode(keyCode: UInt16(kVK_ANSI_V), modifierFlags: .command) == nil)
        let disabled = DisplayKeyEquivalentPolicy(sendsCommandToGuest: false, mapsCommandEditingToControl: true)
        #expect(disabled.commandEditingScancode(keyCode: UInt16(kVK_ANSI_V), modifierFlags: .command) == 0x2F,
                "The explicit editing mapping must still work when general Command forwarding is off")
    }

    @Test func controlChordStepsReleaseSuperOnlyWhenItIsAlreadyOnTheWire() {
        // Normal lazy mode: no Super on the wire, so the chord is only Ctrl+key (QA3-01).
        #expect(DisplayKeyEquivalentPolicy.controlChordSteps(scancode: 0x2E, superScancode: nil)
                == [.down(0x1D), .down(0x2E), .up(0x2E), .up(0x1D)])
        // Mapping enabled while Command was held (or a non-mapped chord ran first): the Super
        // press that is already down is released for the chord and re-armed afterwards.
        #expect(DisplayKeyEquivalentPolicy.controlChordSteps(scancode: 0x2F, superScancode: 0x15B)
                == [.up(0x15B), .down(0x1D), .down(0x2F), .up(0x2F), .up(0x1D)])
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
                   charactersIgnoringModifiers: "c", menuHandled: false) == .guest,
                "The explicit ⌘C/⌘V mapping also works when general Command forwarding is off")
    }

    // MARK: View-level keyboard routing

    /// QA3-01 regression: with the mapping on, the Command press must not forward Super at all.
    /// This asserts the whole event stream from Command-down to Command-up, so a bare
    /// Super down/up pair cannot hide behind a `removeAll()`.
    @Test func mappedChordsNeverSendSuperToTheGuest() throws {
        let (window, view, delegate) = try makeView(mapsCommandEditing: true)
        defer { window.close() }
        view.flagsChanged(with: try modifierEvent(Self.commandDownFlags, keyCode: kVK_Command, window: window))
        #expect(delegate.events.isEmpty, "Command-down must not forward a Super press in mapping mode")

        #expect(view.performKeyEquivalent(with: try keyEvent([.command], characters: "c",
                                                              keyCode: kVK_ANSI_C, window: window)))
        // A second mapped chord while Command is still held stays Super-free too.
        #expect(view.performKeyEquivalent(with: try keyEvent([.command], characters: "v",
                                                              keyCode: kVK_ANSI_V, window: window)))
        view.flagsChanged(with: try modifierEvent([], keyCode: kVK_Command, window: window))

        #expect(delegate.events == [
            .keyDown(0x1D), .keyDown(0x2E), .keyUp(0x2E), .keyUp(0x1D),
            .keyDown(0x1D), .keyDown(0x2F), .keyUp(0x2F), .keyUp(0x1D),
        ])
        #expect(!delegate.events.contains(.keyDown(0x15B)))
        #expect(!delegate.events.contains(.keyUp(0x15B)))
    }

    /// Super is pressed only when a non-mapped Command chord actually needs modifier state.
    @Test func superIsPressedLazilyOnlyForANonMappedCommandChord() throws {
        let (window, view, delegate) = try makeView(mapsCommandEditing: true)
        defer { window.close() }
        view.flagsChanged(with: try modifierEvent(Self.commandDownFlags, keyCode: kVK_Command, window: window))
        #expect(view.performKeyEquivalent(with: try keyEvent([.command], characters: "v",
                                                              keyCode: kVK_ANSI_V, window: window)))
        // ⌘⇧V is not an editing chord: Super is pressed immediately before its key-down.
        #expect(view.performKeyEquivalent(with: try keyEvent([.command, .shift], characters: "V",
                                                              keyCode: kVK_ANSI_V, window: window)))
        view.flagsChanged(with: try modifierEvent([], keyCode: kVK_Command, window: window))
        #expect(delegate.events == [
            .keyDown(0x1D), .keyDown(0x2F), .keyUp(0x2F), .keyUp(0x1D),
            .keyDown(0x15B), .keyDown(0x2F),
            // Releasing Command drains the keys AppKit suppressed a key-up for, then Super.
            .keyUp(0x2F), .keyUp(0x15B),
        ])
    }

    @Test func defaultMappingKeepsEagerSuperForwarding() throws {
        let (window, view, delegate) = try makeView(mapsCommandEditing: false)
        defer { window.close() }
        view.flagsChanged(with: try modifierEvent(Self.commandDownFlags, keyCode: kVK_Command, window: window))
        #expect(view.performKeyEquivalent(with: try keyEvent([.command], characters: "v",
                                                              keyCode: kVK_ANSI_V, window: window)))
        view.flagsChanged(with: try modifierEvent([], keyCode: kVK_Command, window: window))
        // The default path is unchanged: Super is pressed with Command and V follows as Super+V.
        #expect(delegate.events == [
            .keyDown(0x15B), .keyDown(0x2F), .keyUp(0x2F), .keyUp(0x15B),
        ])
    }

    // MARK: Session scope (QA3-02)

    @Test func clipboardToggleIsSessionScopedAndNeverPersisted() throws {
        let suite = "clipboard-toolbar-scope-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let general = AppSettings(defaults: defaults)
        #expect(general.shareClipboard, "Sharing is the factory default")
        let first = SessionController(profile: ConnectionProfile(host: "first.example.invalid"),
                                      settings: general)
        let second = SessionController(profile: ConnectionProfile(host: "second.example.invalid"),
                                       settings: general)
        defer { first.stop(); second.stop() }
        #expect(first.clipboardSharing.isEnabled, "A new session follows the General default")
        #expect(second.clipboardSharing.isEnabled)

        first.clipboardSharing.isEnabled = false
        #expect(!first.clipboardSharing.isEnabled)
        #expect(second.clipboardSharing.isEnabled, "A session toggle must not reach other open sessions")
        #expect(general.shareClipboard, "The session toggle must not write the General setting")
        #expect(AppSettings(defaults: defaults).shareClipboard, "The session toggle must not persist")

        // General changes still work as the default for sessions that never overrode it.
        general.shareClipboard = false
        #expect(!second.clipboardSharing.isEnabled)
    }

    @Test func sessionClipboardChoiceSurvivesReconnectCarryOver() throws {
        let settings = isolatedSettings()
        settings.shareClipboard = false
        let context = ReconnectContext(attempt: 1,
                                       carryOver: SessionCarryOver(clipboardSharing: true))
        let controller = SessionController(profile: ConnectionProfile(host: "reconnect.example.invalid"),
                                           settings: settings, reconnect: context)
        defer { controller.stop() }
        #expect(controller.clipboardSharing.isEnabled)
        #expect(!settings.shareClipboard, "The carried session choice is not a General preference")
    }

    // MARK: Mapping preference scope (QA3-03)

    @Test func commandEditingMappingAppliesToNewSessionsFromTheirSettings() throws {
        let factory = isolatedSettings()
        #expect(factory.mapCommandEditingToControl)
        let defaultSession = SessionController(profile: ConnectionProfile(host: "mapping-default.example.invalid"),
                                               settings: factory)
        defer { defaultSession.stop() }
        #expect(try #require(defaultSession.displayView).mapsCommandEditingToControl)

        // A user who turns the setting off gets the old Super+C/V/X forwarding in new sessions.
        let off = isolatedSettings()
        off.mapCommandEditingToControl = false
        let disabled = SessionController(profile: ConnectionProfile(host: "mapping-off.example.invalid"),
                                         settings: off)
        defer { disabled.stop() }
        #expect(try #require(disabled.displayView).mapsCommandEditingToControl == false)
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
        // Setup noise: becoming first responder syncs Caps Lock. Tests below assert the whole
        // stream starting at Command-down, so they must not clear events afterwards.
        delegate.events.removeAll()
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
