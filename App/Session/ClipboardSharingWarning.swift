import Foundation

/// When the one-time clipboard-sharing notice may be shown at launch.
///
/// The notice is part of the default-on clipboard behaviour: it explains that the Mac
/// clipboard is shared while a session window is active and offers to turn sharing off. It is
/// an inline banner, never a modal, so it can never block a UI test or a connection.
///
/// Automation override (deterministic for UI tests):
/// - Environment `SPICECLIENT_CLIPBOARD_WARNING`: `always`/`show`/`1` forces the notice,
///   `never`/`suppress`/`off`/`0` hides it.
/// - Launch argument `-SPICEClientClipboardWarningAlways` / `-SPICEClientClipboardWarningNever`.
/// - Under XCTest the notice is suppressed unless the environment forces it on, so hosted
///   tests and UI tests never depend on the user's persisted acknowledgement.
enum ClipboardSharingWarningLaunch: Equatable, Sendable {
    /// Show once for new installs, hidden after the user acknowledges it.
    case automatic
    /// Always show, even when acknowledged or when running under tests.
    case always
    /// Never show, even for a new install.
    case never

    /// The environment variable UI tests use to make the notice deterministic.
    static let environmentKey = "SPICECLIENT_CLIPBOARD_WARNING"

    /// The launch argument that forces the notice on.
    static let alwaysArgument = "-SPICEClientClipboardWarningAlways"
    /// The launch argument that suppresses the notice.
    static let neverArgument = "-SPICEClientClipboardWarningNever"

    static func current(arguments: [String] = ProcessInfo.processInfo.arguments,
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        runningUnderTests: Bool? = nil) -> ClipboardSharingWarningLaunch {
        switch environment[environmentKey]?.lowercased() {
        case "always", "show", "1", "yes", "true":
            return .always
        case "never", "suppress", "off", "0", "no", "false":
            return .never
        default:
            break
        }
        if arguments.contains(alwaysArgument) { return .always }
        if arguments.contains(neverArgument) { return .never }
        return isRunningUnderTests(environment: environment, override: runningUnderTests) ? .never : .automatic
    }

    /// `true` when the process is a hosted XCTest or any XCTest-based runner.
    static func isRunningUnderTests(environment: [String: String] = ProcessInfo.processInfo.environment,
                                    override: Bool? = nil) -> Bool {
        if let override { return override }
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
    }
}

/// Whether the clipboard-sharing notice is due right now.
///
/// Pure and independent of SwiftUI/UserDefaults so hosted tests can cover every combination
/// (new install, acknowledged, sharing turned off, automation override).
struct ClipboardSharingWarningPolicy: Equatable, Sendable {
    var launch: ClipboardSharingWarningLaunch
    /// The user dismissed the notice (persisted).
    var acknowledged: Bool
    /// The General `shareClipboard` default is on, i.e. there is something to warn about.
    var sharingEnabled: Bool

    var shouldShow: Bool {
        switch launch {
        case .never:
            return false
        case .always:
            return true
        case .automatic:
            return sharingEnabled && !acknowledged
        }
    }
}
