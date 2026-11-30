import SwiftUI

/// Presentation state of the session's Clipboard toolbar item.
///
/// Pure value type: the view supplies the live values (guest agent state plus the session's
/// preference snapshot) and this decides the wording, enablement and accessibility value, so
/// the toolbar contract can be covered by hosted tests without a guest.
struct ClipboardToolbarState: Equatable {
    /// The SPICE session is connected (the guest agent is only observed after that).
    var connected: Bool
    /// The vdagent connection is up.
    var agentConnected: Bool
    /// The guest agent advertises clipboard-by-demand, i.e. it can share the clipboard.
    var available: Bool
    /// The session's effective `shareClipboard` choice (General default or session override).
    var sharingEnabled: Bool

    /// Sharing is on and usable right now; the icon fills to show it at a glance.
    var isActive: Bool { connected && available && sharingEnabled }

    var canToggleSharing: Bool { connected && available }

    var symbol: String { isActive ? "doc.on.clipboard.fill" : "doc.on.clipboard" }

    /// Short toolbar help (macOS tooltip).
    var help: String {
        guard connected else {
            return String(localized: "Clipboard sharing becomes available when the session connects")
        }
        guard available else {
            return String(localized: "Clipboard sharing needs the SPICE guest agent (spice-vdagent) in the virtual machine")
        }
        return String(localized: "Share the Mac clipboard with the virtual machine")
    }

    var accessibilityValue: String {
        guard connected else { return String(localized: "Not connected") }
        guard available else { return String(localized: "The guest agent does not support clipboard sharing") }
        return sharingEnabled ? String(localized: "On") : String(localized: "Off")
    }

    /// Why sharing cannot be enabled, or `nil` when the menu can offer the toggle.
    ///
    /// Distinguishes a missing agent from an agent that is connected but does not advertise
    /// clipboard support: both need spice-vdagent, but the user action is different.
    var availabilityNote: String? {
        guard connected, !available else { return nil }
        if agentConnected {
            return String(localized: "The guest agent is connected but does not offer clipboard sharing. Update spice-vdagent in the virtual machine and reconnect.")
        }
        return String(localized: "Clipboard sharing needs the SPICE guest agent (spice-vdagent) running in the virtual machine.")
    }

    /// The guest pastes with its own shortcut; Command is only a paste shortcut on macOS guests.
    static let pasteHint = String(
        localized: "Copy on the Mac, paste in the guest with the guest’s own shortcut (Ctrl+V on Windows/Linux; Cmd+V only if the guest uses macOS)."
    )
}

/// Session toolbar menu for clipboard sharing: shows agent support and toggles clipboard
/// sharing for this session only, without writing or opening the General preference.
struct ClipboardToolbarItem: View {
    @Bindable var controller: SessionController
    let connected: Bool

    var body: some View {
        let state = ClipboardToolbarState(connected: connected,
                                          agentConnected: controller.agentConnected,
                                          available: controller.clipboardAvailable,
                                          sharingEnabled: controller.clipboardSharing.isEnabled)
        Menu {
            if let note = state.availabilityNote {
                Text(note)
            } else if state.available {
                Text("The guest agent supports clipboard sharing.")
            }
            Toggle("Share Clipboard in This Session", isOn: Binding(
                get: { controller.clipboardSharing.isEnabled },
                set: { controller.clipboardSharing.isEnabled = $0 }
            ))
            .disabled(!state.canToggleSharing)
            Toggle("Send ⌘C/⌘V as Ctrl+C/V for this guest", isOn: Binding(
                get: { controller.sessionSettings.mapCommandEditingToControl },
                set: { controller.setCommandEditingMapping($0) }
            ))
            Text("Press ⌘C and ⌘V on the Mac. Windows/Linux guests receive Ctrl+C/V, so you do not need to press Control yourself. Applies immediately to this session.")
            Divider()
            Text("Clipboard diagnostics")
            Text("Session: \(connected ? "connected" : "not connected")")
            Text("SPICE guest agent: \(controller.agentConnected ? "connected" : "not connected")")
            Text("Clipboard support: \(state.available ? "available" : "not offered")")
            Text("Sharing: \(controller.clipboardSharing.isEnabled ? "on" : "off")")
            Text("Clipboard uses spice-vdagent in the guest, not the Proxmox QEMU guest agent.")
            if state.isActive {
                Button("Refresh Clipboard Sharing") {
                    Task { await controller.refreshClipboardSharing() }
                }
                Text("If paste still fails, reconnect the VDI session.")
            }
            Divider()
            Text(ClipboardToolbarState.pasteHint)
            Text("Applies to this session only; the General settings switch provides the default.")
            Button("Clipboard Help") {
                MainWindowController.shared.showHelp(topicID: "sharing")
            }
        } label: {
            Label("Clipboard", systemImage: state.symbol)
        }
        .help(state.help)
        .accessibilityIdentifier("clipboardToolbarItem")
        .accessibilityLabel("Clipboard sharing")
        .accessibilityValue(state.accessibilityValue)
        .disabled(!connected)
    }
}
