import AppKit
import SwiftUI

@main
struct SpiceClientApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView(settings: AppSettings.shared)
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About MacOS Spice Client") { AboutWindowController.shared.show() }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { MainWindowController.shared.showSettings() }
                    .keyboardShortcut(",")
            }
            CommandGroup(replacing: .newItem) {
                Button("Connections") { MainWindowController.shared.showCurrentPage() }
                Button("Open Connection File…") { SessionWindowManager.shared.presentOpenPanel() }
                    .keyboardShortcut("o")
                Button("Virtual Machines…") { MainWindowController.shared.showProxmox() }
                    .keyboardShortcut("0")
                if AppFeatureFlags.ravadaUI {
                    Button("My Ravada Desktops…") { MainWindowController.shared.showDesktops() }
                    Button("Open Ravada Portal…") { MainWindowController.shared.showPortal() }
                    Menu("Saved Ravada Portals") { RavadaPortalMenuContent() }
                }
            }
            CommandGroup(replacing: .help) {
                Button("MacOS Spice Client Help") { MainWindowController.shared.showHelp() }
                    .keyboardShortcut("?", modifiers: [.command, .shift])
                Button("Keyboard & Mouse Help") { MainWindowController.shared.showHelp(topicID: "keyboard") }
                Button("Clipboard & Files Help") { MainWindowController.shared.showHelp(topicID: "sharing") }
                Button("Troubleshooting") { MainWindowController.shared.showHelp(topicID: "troubleshooting") }
                Divider()
                Button("Show Clipboard Sharing Notice") { ClipboardSharingNotice.shared.reset() }
                    .help("Show the default-on clipboard sharing notice again.")
            }
            CommandMenu("Session") {
                Button("Send Ctrl+Alt+Del") { SessionWindowManager.shared.keyController?.sendCtrlAltDelete() }
                    // SwiftUI's `.delete` is U+0008 (backspace), but the physical Delete key
                    // reports U+007F to `charactersIgnoringModifiers`, which is what AppKit
                    // matches menu key equivalents against. Declaring U+0008 made this
                    // shortcut unreachable and sent a bare Delete to the guest instead (A01).
                    .keyboardShortcut(KeyEquivalent("\u{7F}"), modifiers: [.control, .option, .command])
                Button("Release Mouse & Keyboard") { SessionWindowManager.shared.releaseAllCaptures() }
                    .help("Releases the captured pointer and held keys. While the pointer is captured, Right Command also does this.")
                Divider()
                // One-shot fallback when the guest agent or display server didn't follow
                // the automatic window/monitor tracking.
                Button("Resize Guest to Window") { SessionWindowManager.shared.keyController?.resizeGuestToWindow() }
                Divider()
                Button("Toggle Full Screen") { SessionWindowManager.shared.keyController?.toggleFullscreen() }
                    .keyboardShortcut("f", modifiers: [.control, .command])
                Divider()
                // Clipboard sharing is session-scoped and lives here as well as in the
                // session toolbar, so it is reachable without the pointer.
                Menu("Clipboard Sharing in This Session") {
                    Button("Turn On") { SessionWindowManager.shared.setClipboardSharingInKeySession(true) }
                    Button("Turn Off") { SessionWindowManager.shared.setClipboardSharingInKeySession(false) }
                }
                // Folder sharing mirrors the session toolbar's Folder menu for the key window.
                FolderShareSessionMenu()
            }
            // The View menu is otherwise empty: offer the session's view commands there too.
            CommandGroup(after: .toolbar) {
                Button("Resize Guest to Window") { SessionWindowManager.shared.keyController?.resizeGuestToWindow() }
                    .help("Ask the guest to match this window’s size once (needs spice-vdagent).")
                Button("Toggle Full Screen") { SessionWindowManager.shared.keyController?.toggleFullscreen() }
                    .help("Switch this window between full screen and windowed.")
            }
        }
    }
}

/// Handles document opening (Finder double-click, browser "Open") and app lifecycle.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var openedFileAtLaunch = false
    private var helpShortcut: ClientHelpShortcut?

    func application(_ application: NSApplication, open urls: [URL]) {
        openedFileAtLaunch = true
        for url in urls { SessionWindowManager.shared.open(url) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        helpShortcut = ClientHelpShortcut()
        // Files opened at launch arrive before this point; otherwise show the welcome window.
        if !openedFileAtLaunch && !SessionWindowManager.shared.hasSessions {
            MainWindowController.shared.showHome()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowController.shared.showCurrentPage()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        helpShortcut?.stop()
        DownloadWatcher.shared.stop()
        MainWindowController.shared.close()
        SessionWindowManager.shared.closeAll()
        VNCWindowManager.shared.closeAll()
    }
}
