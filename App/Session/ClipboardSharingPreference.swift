import Observation

/// Session-scoped clipboard sharing decision (QA3-02).
///
/// The General setting is only the default: every session starts by following it, and the
/// Clipboard toolbar menu can override it for that one session without writing UserDefaults,
/// without affecting other open sessions and without changing future sessions. The override is
/// carried across reconnect through `SessionCarryOver`.
///
/// Observation: reading `isEnabled` while following the General setting tracks both the
/// override and `AppSettings.shareClipboard`, so either change revokes queued sharing
/// synchronously. Once an override exists it wins and General changes no longer touch this
/// session.
@MainActor
@Observable
final class ClipboardSharingPreference {
    /// `nil` = follow the General setting; otherwise the session's explicit choice.
    private(set) var sessionOverride: Bool?
    private let settings: AppSettings

    init(settings: AppSettings, sessionOverride: Bool? = nil) {
        self.settings = settings
        self.sessionOverride = sessionOverride
    }

    /// Effective sharing for this session.
    var isEnabled: Bool {
        get { sessionOverride ?? settings.shareClipboard }
        set { sessionOverride = newValue }
    }
}
