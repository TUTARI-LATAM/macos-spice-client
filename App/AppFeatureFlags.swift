import Foundation

/// App-level switches for features that ship in the build before their user interface is ready.
///
/// The implementation behind a disabled flag stays compiled and tested (views, models, package
/// code and hosted tests). Only user-facing entry points are omitted, so flipping a flag back to
/// `true` restores the feature without touching the rest of the app.
enum AppFeatureFlags {
    /// Ravada portal, native "My Desktops", saved portals, their Settings pane and Help topic.
    ///
    /// Off while the Ravada experience is still being stabilised. With it off, launching the app
    /// never reads saved portal profiles, never creates a `WKWebView` and never offers a Ravada
    /// menu item, button or Help section. Connections offers Proxmox, Open Connection File,
    /// Settings and Help only.
    static let ravadaUI = false
}
