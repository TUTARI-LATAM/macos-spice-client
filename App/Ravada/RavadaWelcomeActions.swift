import SwiftUI

/// Ravada entry points on the Connections screen.
///
/// Kept behind `AppFeatureFlags.ravadaUI` so that a disabled flag never instantiates this view:
/// creating it reads the saved portal profiles (`RavadaPortalStore.shared`).
struct RavadaWelcomeActions: View {
    @Bindable private var portals = RavadaPortalStore.shared

    var body: some View {
        VStack(spacing: 16) {
            Button("My Ravada Desktops…") { MainWindowController.shared.showDesktops() }
                .controlSize(.large)
                .accessibilityIdentifier("openRavadaDesktops")
            Button("Open Ravada Portal…") { MainWindowController.shared.showPortal() }
                .controlSize(.large)
            if !portals.favorites.isEmpty {
                Menu("Favorite Ravada Portals") {
                    ForEach(portals.favorites) { profile in
                        Button(profile.name) { MainWindowController.shared.showPortal(profileID: profile.id) }
                    }
                }
                .accessibilityIdentifier("ravadaFavoritePortals")
            }
        }
    }
}
