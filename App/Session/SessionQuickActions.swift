import SwiftUI

/// The compact quick actions in the session toolbar.
///
/// They live in one menu next to the existing USB, ISO, files, microphone, clipboard, power and
/// smartcard controls, so the toolbar gains four actions without gaining four buttons. Every
/// action no-ops safely when its preconditions are not met, which also keeps them harmless
/// while a session is connecting, ended or reconnecting.
enum SessionQuickAction: String, CaseIterable, Identifiable, Sendable {
    /// Releases the captured pointer and every held key/button in every session (the same
    /// action as Session ▸ Release Mouse & Keyboard, without duplicating the Right Command
    /// monitor).
    case releaseMouseKeyboard
    /// One explicit fallback request for the key window's head (Session ▸ Resize Guest to
    /// Window).
    case resizeGuestToWindow
    /// Toggles full screen for the session window.
    case toggleFullScreen
    /// Sends the guest secure-attention sequence (Session ▸ Send Ctrl+Alt+Del).
    case sendCtrlAltDelete

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .releaseMouseKeyboard: "Release Mouse & Keyboard"
        case .resizeGuestToWindow: "Resize Guest to Window"
        case .toggleFullScreen: "Toggle Full Screen"
        case .sendCtrlAltDelete: "Send Ctrl+Alt+Del"
        }
    }

    var symbol: String {
        switch self {
        case .releaseMouseKeyboard: "cursorarrow.motionlines"
        case .resizeGuestToWindow: "arrow.down.right.and.arrow.up.left"
        case .toggleFullScreen: "arrow.up.left.and.arrow.down.right"
        case .sendCtrlAltDelete: "command.square"
        }
    }

    /// Tooltip for the menu item. Explains the precondition instead of silently doing nothing.
    var help: String {
        switch self {
        case .releaseMouseKeyboard:
            String(localized: "Releases the captured pointer and any held keys or buttons in every session. While the pointer is captured, Right Command also does this.")
        case .resizeGuestToWindow:
            String(localized: "Ask the guest to match this window’s size once. Needs the SPICE guest agent (spice-vdagent).")
        case .toggleFullScreen:
            String(localized: "Switch this window between full screen and windowed.")
        case .sendCtrlAltDelete:
            String(localized: "Send Ctrl+Alt+Del (secure attention) to the guest.")
        }
    }

    /// Stable accessibility/UI-test identifier for the menu item.
    var accessibilityIdentifier: String {
        switch self {
        case .releaseMouseKeyboard: "sessionQuickActionReleaseMouseKeyboard"
        case .resizeGuestToWindow: "sessionQuickActionResizeGuestToWindow"
        case .toggleFullScreen: "sessionQuickActionToggleFullScreen"
        case .sendCtrlAltDelete: "sessionQuickActionSendCtrlAltDelete"
        }
    }
}

/// Enablement of the quick actions for one session. Pure value type so the toolbar contract is
/// covered by hosted tests without a guest.
struct SessionQuickActionsState: Equatable, Sendable {
    /// The SPICE session is connected.
    var connected: Bool
    /// The guest agent is connected (required for a guest resize request).
    var agentConnected: Bool
    /// The session window is currently full screen (informational for the menu wording).
    var isFullScreen: Bool

    func isEnabled(_ action: SessionQuickAction) -> Bool {
        switch action {
        case .releaseMouseKeyboard, .sendCtrlAltDelete:
            // Input release and secure attention only mean something in a live session; the
            // controller also guards them so a disconnected invocation cannot reach the wire.
            return connected
        case .resizeGuestToWindow:
            return connected && agentConnected
        case .toggleFullScreen:
            return true
        }
    }
}

/// Session toolbar menu with the quick actions (toolbar item group).
struct SessionQuickActionsMenu: View {
    @Bindable var controller: SessionController

    var body: some View {
        let state = controller.quickActionsState
        Menu {
            ForEach(SessionQuickAction.allCases) { action in
                if action == .sendCtrlAltDelete {
                    Divider()
                }
                Button {
                    controller.perform(action)
                } label: {
                    Label(action.title, systemImage: action.symbol)
                }
                .disabled(!state.isEnabled(action))
                .help(action.help)
                .accessibilityIdentifier(action.accessibilityIdentifier)
            }
        } label: {
            Label("Session Actions", systemImage: "cursorarrow.motionlines")
        }
        .help("Release input, resize the guest, toggle full screen or send Ctrl+Alt+Del")
        .accessibilityIdentifier("sessionQuickActions")
        .accessibilityLabel("Session actions")
    }
}
