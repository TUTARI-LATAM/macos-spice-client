import AppKit
import Observation
import SwiftUI

/// The session whose window is key, so menu commands such as Session ▸ Folder Sharing can
/// mirror the toolbar and disable themselves without a live session. `SessionWindowManager`
/// updates it from `NSWindow.didBecomeKeyNotification` and after opening/replacing a session.
@MainActor
@Observable
final class SessionMenuCenter {
    static let shared = SessionMenuCenter()

    private(set) var keyController: SessionController?

    func update(_ controller: SessionController?) {
        guard keyController !== controller else { return }
        keyController = controller
    }
}

/// Pure presentation state of the session toolbar Folder menu, covered by hosted tests
/// without a guest. The menu stays visible but disabled when folder sharing cannot be used,
/// so its tooltip can explain why.
struct FolderShareMenuState: Equatable, Sendable {
    var connected: Bool
    var state: FolderShareController.State
    var channelAvailable: Bool
    var hasFolder: Bool
    var folderName: String?
    var allowGuestWrite: Bool
    var clientCount: Int

    var canChooseFolder: Bool { connected && channelAvailable && state != .closed }
    var canStopSharing: Bool { connected && hasFolder }
    var canToggleGuestWrite: Bool { connected && hasFolder && channelAvailable }
    /// The whole control is disabled while there is no live session to share from, or while
    /// the server offers no webdav channel and nothing is selected.
    var isEnabled: Bool { connected && (channelAvailable || hasFolder) }

    var symbol: String { hasFolder ? "folder.fill" : "folder" }

    /// Status header of the menu. Matches the four user-visible states plus the ended case.
    var statusText: String {
        if state == .closed { return String(localized: "Session ended") }
        if !connected { return String(localized: "Not connected") }
        // The channel is authoritative: a folder can stay selected (and keep its
        // security scope for a reconnect) while nothing is served. Saying "Shared"
        // then would claim a live mount that does not exist.
        if !channelAvailable { return String(localized: "Folder sharing unavailable") }
        if hasFolder, let folderName { return String(localized: "Shared: \(folderName)") }
        if state == .waitingForGuest { return String(localized: "Waiting for spice-webdavd in the guest") }
        return String(localized: "Stopped")
    }

    /// Why the feature cannot be used, or nil when it can.
    var availabilityNote: String? {
        if !connected {
            return String(localized: "Connect to a virtual machine to share a folder with it.")
        }
        if channelAvailable { return nil }
        return String(localized: "Folder sharing isn’t available for this virtual machine. Enable Spice Enhancements → Folder Sharing on the VM, then install and start spice-webdavd in the guest.")
    }

    var guestConnectionsText: String? {
        guard clientCount > 0 else { return nil }
        return clientCount == 1
            ? String(localized: "1 guest connection is using the shared folder.")
            : String(localized: "\(clientCount) guest connections are using the shared folder.")
    }

    var policyNote: String? {
        guard hasFolder else { return nil }
        if allowGuestWrite {
            return String(localized: "Guest writes are on: the virtual machine can create, overwrite and delete files in this folder. Stop sharing to revoke access.")
        }
        return String(localized: "The guest can read everything in this folder, including hidden files and subfolders, while sharing is on.")
    }

    var help: String {
        if !connected {
            return String(localized: "Connect to a virtual machine to share a folder with it over SPICE WebDAV.")
        }
        if !channelAvailable, !hasFolder {
            return String(localized: "Folder sharing isn’t available for this virtual machine. Enable Spice Enhancements → Folder Sharing on the VM, then install and start spice-webdavd in the guest.")
        }
        if hasFolder, let folderName {
            return allowGuestWrite
                ? String(localized: "“\(folderName)” is shared with guest writes on. The virtual machine can create, overwrite and delete files in it.")
                : String(localized: "“\(folderName)” is shared read-only. The guest can read everything in it, including hidden files.")
        }
        return String(localized: "Share a folder from this Mac with the virtual machine over SPICE WebDAV")
    }
}

/// Menu content shared by the session toolbar and the Session menu.
struct FolderShareMenuContent: View {
    let folder: FolderShareController
    let connected: Bool

    var body: some View {
        let state = FolderShareMenuState(connected: connected, state: folder.state,
                                         channelAvailable: folder.channelAvailable,
                                         hasFolder: folder.selectedFolder != nil,
                                         folderName: folder.folderName,
                                         allowGuestWrite: folder.allowGuestWrite,
                                         clientCount: folder.clientCount)
        Text(state.statusText)
            .accessibilityIdentifier("folderShareStatus")
        Button(folder.selectedFolder == nil ? "Share Folder…" : "Change Folder…") {
            Task { await folder.chooseFolder() }
        }
        .disabled(!state.canChooseFolder)
        .accessibilityIdentifier("folderShareChoose")
        if state.hasFolder {
            Button("Stop Sharing") {
                Task { await folder.stopSharing() }
            }
            .disabled(!state.canStopSharing)
            .accessibilityIdentifier("folderShareStop")
            Toggle(isOn: Binding(get: { folder.allowGuestWrite }, set: { enabled in
                // The controller asks for confirmation before the policy changes.
                Task { await folder.setAllowGuestWrite(enabled) }
            })) {
                Text("Allow Guest to Write")
            }
            .disabled(!state.canToggleGuestWrite)
            .accessibilityIdentifier("folderShareAllowWrite")
            Button("Reveal in Finder") { folder.revealInFinder() }
                .disabled(!folder.canRevealInFinder)
                .accessibilityIdentifier("folderShareReveal")
        }
        if let note = state.availabilityNote {
            Text(note)
        }
        if let connections = state.guestConnectionsText {
            Text(connections)
        }
        if let policy = state.policyNote {
            Divider()
            Text(policy)
        }
    }
}

/// The compact Folder control in the session toolbar (folder icon).
struct FolderShareToolbarItem: View {
    let folder: FolderShareController
    let connected: Bool

    var body: some View {
        let state = FolderShareMenuState(connected: connected, state: folder.state,
                                         channelAvailable: folder.channelAvailable,
                                         hasFolder: folder.selectedFolder != nil,
                                         folderName: folder.folderName,
                                         allowGuestWrite: folder.allowGuestWrite,
                                         clientCount: folder.clientCount)
        Menu {
            FolderShareMenuContent(folder: folder, connected: connected)
        } label: {
            Label("Folder", systemImage: state.symbol)
        }
        .help(state.help)
        .disabled(!state.isEnabled)
        .accessibilityIdentifier("folderShareMenu")
        .accessibilityLabel("Folder sharing")
    }
}

/// Session ▸ Folder Sharing: mirrors the toolbar menu for the key window's session, so the
/// same actions are reachable without the pointer. Resolves the session at invocation time.
struct FolderShareSessionMenu: View {
    @Bindable private var center = SessionMenuCenter.shared

    var body: some View {
        let controller = center.keyController
        Menu("Folder Sharing") {
            if let controller {
                FolderShareMenuContent(folder: controller.folderShare,
                                       connected: controller.phase == .connected)
            } else {
                Text("Open a desktop to share a folder with the guest.")
            }
        }
        .disabled(controller == nil)
    }
}
