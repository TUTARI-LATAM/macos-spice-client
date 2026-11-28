import Foundation

/// Reconnect rule: a new connection may replace a running session only if it protects at
/// least as much of that session as the profile it replaces.
///
/// Automatic reconnects are not the same trust decision as opening a connection file: the
/// user already accepted the original session, and reconnecting never asks again. Without
/// this rule a server that stops offering TLS, drops a channel from `secure-channels`, or
/// turns a partially encrypted profile into a plaintext one would silently send the
/// screen, keystrokes and clipboard in the clear.
///
/// The rule is symmetric with ``ConnectionProfile/plaintextExposure``: a channel is
/// ``ChannelName``-granular, and ``PlaintextExposure`` is the single source of truth for
/// which channels may travel over the plain port.
public enum TransportSecurity {
    /// Whether `next` protects at least every channel that `previous` protects.
    ///
    /// - ``PlaintextExposure/unencrypted`` has no protection left to lose.
    /// - ``PlaintextExposure/encrypted`` can never be weakened; moving *to* it is always
    ///   allowed (it is an upgrade).
    /// - ``PlaintextExposure/partial(channels:)`` may only shrink its set of plaintext
    ///   channels; adding one would expose traffic that was previously encrypted.
    public static func preservesEncryption(from previous: ConnectionProfile, to next: ConnectionProfile) -> Bool {
        switch (previous.plaintextExposure, next.plaintextExposure) {
        case (_, .encrypted), (.unencrypted, _):
            return true
        case (.partial(let before), .partial(let after)):
            return after.isSubset(of: before)
        default:
            return false
        }
    }

    /// Enforces ``preservesEncryption(from:to:)`` for a reconnect candidate.
    ///
    /// - Throws: ``ReconnectSecurityError/encryptionWouldBeWeakened`` when `next` would send
    ///   traffic in the clear that `previous` protected.
    public static func requirePreservedEncryption(from previous: ConnectionProfile,
                                                  to next: ConnectionProfile) throws {
        guard preservesEncryption(from: previous, to: next) else {
            throw ReconnectSecurityError.encryptionWouldBeWeakened
        }
    }
}

/// A reconnect was refused because it would have weakened the transport.
public enum ReconnectSecurityError: Error, Equatable, Sendable, LocalizedError {
    /// The candidate profile would send more traffic in the clear than the session it
    /// would replace.
    case encryptionWouldBeWeakened

    public var errorDescription: String? {
        switch self {
        case .encryptionWouldBeWeakened:
            "Reconnecting would use a connection that is less encrypted than the current session. "
                + "For your security the session was not reconnected. Open a new connection file "
                + "from the original source, or ask the server administrator to restore TLS."
        }
    }
}
