import Foundation
import Observation

/// Persisted acknowledgement for the default-on clipboard-sharing notice.
///
/// The General `shareClipboard` default is on for new installs, so the first launch explains
/// that the Mac clipboard is shared while a session window is active. The notice is an inline
/// banner: dismissing it remembers the acknowledgement (never nag again) and "Turn Off
/// Clipboard Sharing" also changes the General setting. Settings and Help can call ``reset()``
/// to show it again.
@MainActor
@Observable
final class ClipboardSharingNotice {
    static let shared = ClipboardSharingNotice()

    /// UserDefaults key holding the persisted acknowledgement.
    static let acknowledgedDefaultsKey = "clipboardSharingWarningAcknowledged"

    private let defaults: UserDefaults
    let launch: ClipboardSharingWarningLaunch
    private(set) var acknowledged: Bool

    init(defaults: UserDefaults = .standard,
         launch: ClipboardSharingWarningLaunch = .current()) {
        self.defaults = defaults
        self.launch = launch
        self.acknowledged = defaults.bool(forKey: Self.acknowledgedDefaultsKey)
    }

    /// Whether the banner should be visible for this effective sharing state.
    func isVisible(sharingEnabled: Bool) -> Bool {
        ClipboardSharingWarningPolicy(launch: launch,
                                      acknowledged: acknowledged,
                                      sharingEnabled: sharingEnabled).shouldShow
    }

    /// The user closed the notice without changing sharing.
    func dismiss() {
        setAcknowledged(true)
    }

    /// "Turn Off Clipboard Sharing": the General default becomes off and the notice is
    /// acknowledged, so it does not come back on the next launch.
    func turnOffSharing(_ settings: AppSettings) {
        settings.shareClipboard = false
        setAcknowledged(true)
    }

    /// Shows the notice again (Settings ▸ General ▸ Clipboard and the Help menu). It appears
    /// in the main window on any page, and in a session window while sharing is on.
    func reset() {
        setAcknowledged(false)
    }

    private func setAcknowledged(_ value: Bool) {
        acknowledged = value
        defaults.set(value, forKey: Self.acknowledgedDefaultsKey)
    }
}
