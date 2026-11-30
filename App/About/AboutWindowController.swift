import AppKit
import SwiftUI

/// The explicit About window. It reads the bundle, so a DMG built for version X and an
/// installed app cannot silently disagree about the version shown to the user.
@MainActor
final class AboutWindowController: NSWindowController {
    static let shared = AboutWindowController()

    private convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 330),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = String(localized: "About MacOS Spice Client")
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: AboutView())
        self.init(window: window)
    }

    func show() {
        window?.center()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct AboutView: View {
    private var icon: NSImage? { NSApp.applicationIconImage }

    var body: some View {
        VStack(spacing: 12) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 72, height: 72)
                    .accessibilityHidden(true)
            }
            Text("MacOS Spice Client")
                .font(.title2.weight(.semibold))
            Text("Version \(AppVersion.displayString)")
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .accessibilityIdentifier("aboutVersion")
            Text("Native macOS SPICE client")
                .font(.callout)
                .foregroundStyle(.secondary)
            Divider()
            VStack(spacing: 4) {
                Text("TUTARI-LATAM/macos-spice-client")
                    .font(.caption)
                Text("SPICE protocol implemented in Swift · Metal rendering")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("Project on GitHub") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/TUTARI-LATAM/macos-spice-client")!)
                }
                Button("Documentation") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/TUTARI-LATAM/macos-spice-client/tree/main/docs")!)
                }
            }
            Button("Close") { AboutWindowController.shared.close() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(width: 420, height: 330)
    }
}
