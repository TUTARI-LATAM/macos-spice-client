import Foundation
import Testing
@testable import SpiceClient

/// The default-on clipboard sharing notice: launch suppression for tests, the pure show/hide
/// policy and the persisted acknowledgement behind the inline banner.
@MainActor
struct ClipboardSharingWarningTests {
    // MARK: Launch configuration

    @Test func normalLaunchShowsTheNoticeUntilAcknowledged() {
        #expect(ClipboardSharingWarningLaunch.current(arguments: [], environment: [:],
                                                      runningUnderTests: false) == .automatic)
        // The real XCTest markers are detected even without an explicit override.
        #expect(ClipboardSharingWarningLaunch.isRunningUnderTests(
            environment: ["XCTestConfigurationFilePath": "/tmp/tests.xctestconfiguration"]))
        #expect(ClipboardSharingWarningLaunch.isRunningUnderTests(
            environment: ["XCTestBundlePath": "/tmp/Tests.xctest"]))
        #expect(ClipboardSharingWarningLaunch.current(arguments: [], environment: [:],
                                                      runningUnderTests: true) == .never)
    }

    @Test func automationCanForceTheNoticeOnOrOff() {
        // Environment switch (what SpiceClientUITests uses to stay deterministic).
        #expect(ClipboardSharingWarningLaunch.current(
            arguments: [], environment: ["SPICECLIENT_CLIPBOARD_WARNING": "never"],
            runningUnderTests: false) == .never)
        #expect(ClipboardSharingWarningLaunch.current(
            arguments: [], environment: ["SPICECLIENT_CLIPBOARD_WARNING": "always"],
            runningUnderTests: true) == .always)
        #expect(ClipboardSharingWarningLaunch.current(
            arguments: [], environment: ["SPICECLIENT_CLIPBOARD_WARNING": "0"],
            runningUnderTests: false) == .never)
        // Launch arguments use the UserDefaults-style spelling.
        #expect(ClipboardSharingWarningLaunch.current(
            arguments: ["-SPICEClientClipboardWarningNever"], environment: [:],
            runningUnderTests: false) == .never)
        #expect(ClipboardSharingWarningLaunch.current(
            arguments: ["-SPICEClientClipboardWarningAlways"], environment: [:],
            runningUnderTests: true) == .always)
        // An unrecognised environment value falls back to the normal rules.
        #expect(ClipboardSharingWarningLaunch.current(
            arguments: [], environment: ["SPICECLIENT_CLIPBOARD_WARNING": "maybe"],
            runningUnderTests: false) == .automatic)
    }

    // MARK: Policy

    @Test func noticeIsDueOnceForANewInstallWithSharingOn() {
        func policy(_ launch: ClipboardSharingWarningLaunch, acknowledged: Bool,
                    sharingEnabled: Bool) -> ClipboardSharingWarningPolicy {
            ClipboardSharingWarningPolicy(launch: launch, acknowledged: acknowledged,
                                          sharingEnabled: sharingEnabled)
        }

        #expect(policy(.automatic, acknowledged: false, sharingEnabled: true).shouldShow)
        #expect(!policy(.automatic, acknowledged: true, sharingEnabled: true).shouldShow,
                "An acknowledged notice must not nag on every launch")
        #expect(!policy(.automatic, acknowledged: false, sharingEnabled: false).shouldShow,
                "Nothing is shared when the General setting is off")
        // Automation overrides win in both directions.
        #expect(policy(.always, acknowledged: true, sharingEnabled: false).shouldShow)
        #expect(!policy(.never, acknowledged: false, sharingEnabled: true).shouldShow)
    }

    // MARK: Persisted acknowledgement

    @Test func dismissalPersistsAndResetShowsItAgain() throws {
        let suite = "clipboard-notice-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let notice = ClipboardSharingNotice(defaults: defaults, launch: .automatic)
        #expect(notice.isVisible(sharingEnabled: true))
        notice.dismiss()
        #expect(!notice.isVisible(sharingEnabled: true))
        #expect(defaults.bool(forKey: ClipboardSharingNotice.acknowledgedDefaultsKey))
        // A later launch remembers the choice.
        let nextLaunch = ClipboardSharingNotice(defaults: defaults, launch: .automatic)
        #expect(nextLaunch.acknowledged)
        #expect(!nextLaunch.isVisible(sharingEnabled: true))

        // Settings/Help re-show it.
        nextLaunch.reset()
        #expect(!defaults.bool(forKey: ClipboardSharingNotice.acknowledgedDefaultsKey))
        #expect(ClipboardSharingNotice(defaults: defaults, launch: .automatic)
            .isVisible(sharingEnabled: true))
    }

    @Test func turnOffChangesTheGeneralDefaultAndRemembers() throws {
        let suite = "clipboard-notice-off-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let notice = ClipboardSharingNotice(defaults: defaults, launch: .automatic)
        #expect(settings.shareClipboard, "The factory default is on")

        notice.turnOffSharing(settings)
        #expect(!settings.shareClipboard)
        #expect(!notice.isVisible(sharingEnabled: settings.shareClipboard))
        #expect(defaults.bool(forKey: ClipboardSharingNotice.acknowledgedDefaultsKey))
        // The General setting was written, so it survives a relaunch.
        #expect(!AppSettings(defaults: defaults).shareClipboard)
    }
}
