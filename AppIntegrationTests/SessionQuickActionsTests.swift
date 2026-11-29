import Foundation
import SpiceKit
import Testing
@testable import SpiceClient

/// The session toolbar's compact quick actions: enablement, safe no-ops while disconnected and
/// the accessibility metadata the toolbar menu exposes.
@MainActor
struct SessionQuickActionsTests {
    @Test func actionsAreGatedByConnectionAndGuestAgent() throws {
        let controller = makeController()
        defer { controller.stop() }

        var state = controller.quickActionsState
        #expect(!state.isEnabled(.releaseMouseKeyboard), "Nothing to release while connecting")
        #expect(!state.isEnabled(.resizeGuestToWindow))
        #expect(!state.isEnabled(.sendCtrlAltDelete), "Secure attention needs a live session")
        #expect(state.isEnabled(.toggleFullScreen), "The window can always toggle full screen")

        controller.handle(.state(.connected))
        state = controller.quickActionsState
        #expect(state.isEnabled(.releaseMouseKeyboard))
        #expect(state.isEnabled(.sendCtrlAltDelete))
        #expect(!state.isEnabled(.resizeGuestToWindow), "A guest resize needs the guest agent")

        controller.handle(.agentConnected(true))
        state = controller.quickActionsState
        #expect(state.isEnabled(.resizeGuestToWindow))

        controller.handle(.state(.disconnected(SessionFailure(message: "test"))))
        state = controller.quickActionsState
        #expect(!state.isEnabled(.releaseMouseKeyboard))
        #expect(!state.isEnabled(.resizeGuestToWindow))
        #expect(!state.isEnabled(.sendCtrlAltDelete))
        #expect(state.isEnabled(.toggleFullScreen))
    }

    @Test func connectedActionsDispatchToTheController() {
        let controller = makeController()
        defer { controller.stop() }
        controller.handle(.state(.connected))
        controller.handle(.agentConnected(true))
        for action in SessionQuickAction.allCases {
            #expect(controller.quickActionsState.isEnabled(action))
            controller.perform(action)
        }
        // Dispatch is fire-and-forget; the session must stay usable and connected.
        #expect(controller.quickActionsState.connected)
        #expect(controller.quickActionsState.agentConnected)
    }

    @Test func everyQuickActionNoOpsSafelyWhileDisconnected() {
        let controller = makeController()
        defer { controller.stop() }
        #expect(controller.phase == .connecting)
        for action in SessionQuickAction.allCases {
            controller.perform(action)
        }
        // The preconditions held, so nothing changed and nothing crashed.
        #expect(controller.phase == .connecting)
        #expect(!controller.hasCapturedPointer)
    }

    @Test func quickActionsExposeDistinctAccessibilityMetadata() {
        let identifiers = SessionQuickAction.allCases.map(\.accessibilityIdentifier)
        #expect(Set(identifiers).count == SessionQuickAction.allCases.count)
        #expect(identifiers.allSatisfy { $0.hasPrefix("sessionQuickAction") })
        for action in SessionQuickAction.allCases {
            #expect(!action.help.isEmpty, "Every quick action needs a tooltip")
            #expect(!action.symbol.isEmpty)
        }
        // The four requested actions are all present, in toolbar order.
        #expect(SessionQuickAction.allCases == [
            .releaseMouseKeyboard, .resizeGuestToWindow, .toggleFullScreen, .sendCtrlAltDelete,
        ])
    }

    @Test func clipboardMenuCommandNeedsNoKeySession() {
        // Menu commands resolve the key session at invocation time; without a VDI window they
        // are a safe no-op (no crash, no General preference write).
        SessionWindowManager.shared.setClipboardSharingInKeySession(true)
        SessionWindowManager.shared.setClipboardSharingInKeySession(false)
        SessionWindowManager.shared.releaseAllCaptures()
    }

    private func makeController() -> SessionController {
        SessionController(profile: ConnectionProfile(host: "quick-actions.example.invalid"),
                          settings: isolatedSettings())
    }

    private func isolatedSettings() -> AppSettings {
        let suite = "quick-actions-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults, persistChanges: false)
    }
}
