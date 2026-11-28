import Foundation

/// Reconnect rule: a new connection may replace a running session only if it protects at
/// least as much of that session as the profile it replaces.
///
/// Automatic reconnects are not the same trust decision as opening a connection file: the
/// user already accepted the original session, and reconnecting never asks again. Without
/// this rule a server (or a broker answer) that stops offering TLS, drops a channel from
/// `secure-channels`, drops the pinned `ca`, or stops sending `host-subject` could silently
/// send the session in the clear or fall back to system trust/hostname verification.
///
/// The transport part mirrors ``ConnectionProfile/plaintextExposure``: a channel is
/// ``ChannelName``-granular, and ``PlaintextExposure`` is the single source of truth for
/// which channels may travel over the plain port. The identity part mirrors how
/// `SpiceSession.endpoint(for:)` turns `ca` and `host-subject` into TLS verification: a
/// pinned anchor set is the *only* trust, and `host-subject` replaces the hostname check.
public enum TransportSecurity {
    /// Whether `next` protects at least every channel and pins at least the server identity
    /// that `previous` protects.
    public static func preservesEncryption(from previous: ConnectionProfile, to next: ConnectionProfile) -> Bool {
        preservesChannels(from: previous, to: next) && preservesPinnedIdentity(from: previous, to: next)
    }

    /// Whether `next` sends at least every channel that `previous` sent over TLS.
    ///
    /// - ``PlaintextExposure/unencrypted`` has no protection left to lose.
    /// - ``PlaintextExposure/encrypted`` can never be weakened; moving *to* it is always
    ///   allowed (it is an upgrade).
    /// - ``PlaintextExposure/partial(channels:)`` may only shrink its set of plaintext
    ///   channels; adding one would expose traffic that was previously encrypted.
    public static func preservesChannels(from previous: ConnectionProfile, to next: ConnectionProfile) -> Bool {
        switch (previous.plaintextExposure, next.plaintextExposure) {
        case (_, .encrypted), (.unencrypted, _):
            return true
        case (.partial(let before), .partial(let after)):
            return after.isSubset(of: before)
        default:
            return false
        }
    }

    /// Whether `next` keeps the server identity that `previous` pins.
    ///
    /// - A pinned `ca` may be kept or narrowed to a subset of the same certificates
    ///   (fewer anchors is stricter), but may never be dropped, replaced, or widened with a
    ///   new anchor the user did not pin.
    /// - A `host-subject` may be added (stricter than the hostname check) but must not be
    ///   dropped or pointed at a different subject.
    ///
    /// Missing either one makes the TLS verifier fall back to system trust or hostname
    /// verification, which is exactly the silent downgrade a reconnect must not perform.
    public static func preservesPinnedIdentity(from previous: ConnectionProfile, to next: ConnectionProfile) -> Bool {
        if let previousCA = previous.caPEM {
            guard let nextCA = next.caPEM else { return false }
            let previousAnchors = certificates(in: previousCA)
            let nextAnchors = certificates(in: nextCA)
            if previousAnchors.isEmpty || nextAnchors.isEmpty {
                // An unreadable CA never establishes a session (the endpoint refuses it), so
                // there is no live pin to preserve; keep the exact value rather than letting
                // the reconnect silently switch to system trust.
                guard normalizedPEMText(previousCA) == normalizedPEMText(nextCA) else { return false }
            } else if !nextAnchors.isSubset(of: previousAnchors) {
                return false
            }
        }
        if let previousSubject = previous.hostSubject {
            guard let nextSubject = next.hostSubject else { return false }
            return normalizedHostSubject(previousSubject) == normalizedHostSubject(nextSubject)
        }
        return true
    }

    /// The first protection that `next` would lose compared with `previous`, or `nil` when
    /// the reconnect may proceed.
    public static func protectionFailure(from previous: ConnectionProfile,
                                         to next: ConnectionProfile) -> ReconnectSecurityError? {
        if !preservesChannels(from: previous, to: next) {
            return .encryptionWouldBeWeakened
        }
        if !preservesPinnedIdentity(from: previous, to: next) {
            return .certificateTrustWouldBeWeakened
        }
        return nil
    }

    /// Enforces ``preservesEncryption(from:to:)`` for a reconnect candidate, reporting which
    /// protection would have been lost.
    ///
    /// - Throws: ``ReconnectSecurityError/encryptionWouldBeWeakened`` when `next` would send
    ///   traffic in the clear that `previous` protected, or
    ///   ``ReconnectSecurityError/certificateTrustWouldBeWeakened`` when it would stop
    ///   pinning the server certificate/subject that `previous` pinned.
    public static func requirePreservedEncryption(from previous: ConnectionProfile,
                                                  to next: ConnectionProfile) throws(ReconnectSecurityError) {
        if let failure = protectionFailure(from: previous, to: next) { throw failure }
    }

    // MARK: Normalisation

    /// DER bytes of every PEM certificate in `pem`. Tolerates re-wrapped lines, CRLF and a
    /// `ca` value that still carries GKeyFile `\n` escapes; compares certificate sets so a
    /// re-encoding of the same anchors is equivalent.
    private static func certificates(in pem: String) -> Set<[UInt8]> {
        var certificates: Set<[UInt8]> = []
        var collecting = false
        var base64 = ""
        let lines = pem.replacingOccurrences(of: "\\n", with: "\n")
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "-----BEGIN CERTIFICATE-----" {
                collecting = true
                base64 = ""
            } else if line == "-----END CERTIFICATE-----" {
                if collecting, let data = Data(base64Encoded: base64), !data.isEmpty {
                    certificates.insert(Array(data))
                }
                collecting = false
                base64 = ""
            } else if collecting {
                base64 += line
            }
        }
        return certificates
    }

    private static func normalizedPEMText(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    /// Equivalent of `HostSubject.parse` in `SpiceTransport`: split on unescaped commas,
    /// upper-case the attribute type, trim the value, sort so RDN order does not matter.
    /// Returns `nil` when the text cannot be split into `TYPE=value` pairs.
    private static func normalizedHostSubject(_ text: String) -> [String] {
        var attributes: [String] = []
        var current = ""
        var escaping = false
        var parts: [String] = []
        for character in text {
            if escaping {
                current.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else if character == "," {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            guard let equals = trimmed.firstIndex(of: "=") else {
                return [text.trimmingCharacters(in: .whitespaces)]
            }
            let type = trimmed[..<equals].trimmingCharacters(in: .whitespaces).uppercased()
            let value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard !type.isEmpty else { return [text.trimmingCharacters(in: .whitespaces)] }
            attributes.append("\(type)=\(value)")
        }
        return attributes.isEmpty ? [text.trimmingCharacters(in: .whitespaces)] : attributes.sorted()
    }
}

/// A reconnect was refused because it would have weakened the session's protection.
public enum ReconnectSecurityError: Error, Equatable, Sendable, LocalizedError {
    /// The candidate profile would send more traffic in the clear than the session it
    /// would replace.
    case encryptionWouldBeWeakened
    /// The candidate profile would stop pinning the `ca` certificate or the
    /// `host-subject` the session was verified against, falling back to system trust.
    case certificateTrustWouldBeWeakened

    public var errorDescription: String? {
        switch self {
        case .encryptionWouldBeWeakened:
            "Reconnecting would use a connection that is less encrypted than the current session. "
                + "For your security the session was not reconnected. Open a new connection file "
                + "from the original source, or ask the server administrator to restore TLS."
        case .certificateTrustWouldBeWeakened:
            "Reconnecting would no longer verify the server with the certificate the current session "
                + "was pinned to. For your security the session was not reconnected. Open a new "
                + "connection file from the original source, or ask the server administrator to "
                + "restore the CA certificate and host-subject settings."
        }
    }
}
