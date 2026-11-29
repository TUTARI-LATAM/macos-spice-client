import SwiftUI

struct MainWindowView: View {
    @Bindable var navigation: MainWindowController

    var body: some View {
        VStack(spacing: 0) {
            clipboardSharingNotice
            navigationBar
            Divider()
            Group {
                switch navigation.page {
                case .home:
                    WelcomeView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .portal, .desktops, .portals:
                    if AppFeatureFlags.ravadaUI {
                        ravadaPage
                    } else {
                        // The controller refuses to navigate to hidden Ravada pages; this keeps
                        // a stale page value from showing an empty window.
                        WelcomeView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .proxmox:
                    VMListView(store: .shared)
                case .help:
                    ClientHelpView(initialTopicID: navigation.helpTopicID, requestID: navigation.helpRequestID)
                case .settings:
                    SettingsView(settings: .shared)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 480, maxHeight: .infinity)
        .navigationTitle(pageTitle)
    }

    /// First-launch notice for the default-on clipboard sharing. Inline (never modal) so the
    /// main window, Settings and Help stay usable; dismissing it persists the acknowledgement.
    @ViewBuilder
    private var clipboardSharingNotice: some View {
        let notice = ClipboardSharingNotice.shared
        let settings = AppSettings.shared
        if notice.isVisible(sharingEnabled: settings.shareClipboard) {
            ClipboardSharingNoticeBanner(
                message: "While a session window is active, the virtual machine can read your Mac clipboard, including what you copied before connecting. Turn it off here, in Settings, or from a session’s Clipboard menu.",
                dismiss: { notice.dismiss() },
                turnOff: { notice.turnOffSharing(settings) })
            Divider()
        }
    }

    @ViewBuilder
    private var ravadaPage: some View {
        switch navigation.page {
        case .portal:
            RavadaPortalView(model: navigation.model, profileID: navigation.displayedProfile?.id)
        case .desktops:
            if let store = navigation.desktopStore {
                RavadaDesktopListView(store: store, openPortal: { navigation.showPortal(profileID: navigation.displayedProfile?.id) })
            }
        case .portals:
            RavadaSettingsView()
                .frame(maxWidth: 800)
                .frame(maxWidth: .infinity)
        default:
            EmptyView()
        }
    }

    private var navigationBar: some View {
        HStack {
            if navigation.page != .home {
                Button("Connections", systemImage: "house") { navigation.showHome() }
                    .accessibilityIdentifier("showConnectionsHome")
            }
            if AppFeatureFlags.ravadaUI {
                if navigation.page != .portal {
                    Button("Ravada Portal", systemImage: "globe") {
                        navigation.showPortal(profileID: navigation.displayedProfile?.id)
                    }
                    .accessibilityIdentifier("returnToPortal")
                }
                if navigation.page == .portal {
                    Button("My Desktops", systemImage: "desktopcomputer") { navigation.showDesktops() }
                        .accessibilityIdentifier("showRavadaDesktops")
                }
                if navigation.page != .portals {
                    Button("Manage Portals", systemImage: "globe.badge.gearshape") { navigation.showPortals() }
                        .accessibilityIdentifier("showPortalProfiles")
                }
            }
            Spacer()
            Button("Settings", systemImage: "gearshape") { navigation.showSettings() }
                .accessibilityIdentifier("showMainSettings")
        }
        .buttonStyle(.glass)
        .padding(12)
    }

    private var pageTitle: String {
        switch navigation.page {
        case .home: String(localized: "Connections")
        case .portal: String(localized: "Ravada Portal")
        case .portals: String(localized: "Saved Portals")
        case .desktops: String(localized: "My Desktops")
        case .proxmox: String(localized: "Virtual Machines")
        case .settings: String(localized: "Settings")
        case .help: String(localized: "Help")
        }
    }
}
