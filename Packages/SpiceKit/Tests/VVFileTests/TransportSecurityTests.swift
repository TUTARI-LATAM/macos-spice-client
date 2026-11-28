import Foundation
import Testing
@testable import VVFile

/// A reconnect must never turn a protected session into a weaker one (A02): neither the
/// transport (TLS / `secure-channels`) nor the pinned server identity (`ca`, `host-subject`).
@Suite("Reconnect transport security")
struct TransportSecurityTests {
    // MARK: Transport

    @Test func encryptedSessionRejectsAnyDowngrade() {
        let encrypted = profile(tlsPort: 5901)
        #expect(TransportSecurity.preservesEncryption(from: encrypted, to: encrypted))
        #expect(TransportSecurity.preservesEncryption(from: encrypted, to: profile(tlsPort: 5902)))

        // No TLS port at all: everything would be plaintext.
        #expect(!TransportSecurity.preservesEncryption(from: encrypted, to: profile(port: 5900)))
        // Both ports, but only some channels are required to use TLS.
        #expect(!TransportSecurity.preservesEncryption(
            from: encrypted, to: profile(port: 5900, tlsPort: 5901, secure: [.main])))
        // Secure-channels naming every channel is still fully encrypted.
        #expect(TransportSecurity.preservesEncryption(
            from: encrypted, to: profile(port: 5900, tlsPort: 5901, secure: Set(ChannelName.allCases))))
    }

    @Test func partiallyEncryptedSessionMayNotExposeMoreChannels() {
        let partial = profile(port: 5900, tlsPort: 5901, secure: [.main, .inputs])
        // The same protection, or more channels protected, is fine.
        #expect(TransportSecurity.preservesEncryption(from: partial, to: partial))
        #expect(TransportSecurity.preservesEncryption(
            from: partial, to: profile(port: 5900, tlsPort: 5901, secure: [.main, .inputs, .display])))
        #expect(TransportSecurity.preservesEncryption(from: partial, to: profile(tlsPort: 5901)))
        // Losing a secure channel exposes traffic that was encrypted.
        #expect(!TransportSecurity.preservesEncryption(
            from: partial, to: profile(port: 5900, tlsPort: 5901, secure: [.main])))
        // Dropping TLS entirely exposes every remaining channel.
        #expect(!TransportSecurity.preservesEncryption(from: partial, to: profile(port: 5900)))
    }

    @Test func unencryptedSessionHasNothingLeftToWeaken() {
        let plain = profile(port: 5900)
        #expect(TransportSecurity.preservesEncryption(from: plain, to: plain))
        #expect(TransportSecurity.preservesEncryption(from: plain, to: profile(tlsPort: 5901)))
        #expect(TransportSecurity.preservesEncryption(
            from: plain, to: profile(port: 5900, tlsPort: 5901, secure: [.main])))
    }

    // MARK: Pinned certificate / host-subject identity

    @Test func pinnedCertificateCannotFallBackToSystemTrust() {
        var pinned = profile(tlsPort: 5901)
        pinned.caPEM = pem(["QUJD"])
        let unpinned = profile(tlsPort: 5901)

        #expect(!TransportSecurity.preservesPinnedIdentity(from: pinned, to: unpinned))
        #expect(!TransportSecurity.preservesEncryption(from: pinned, to: unpinned))
        // The same holds for a plaintext candidate: transport fails first.
        #expect(!TransportSecurity.preservesEncryption(from: pinned, to: profile(port: 5900)))
    }

    @Test func equalOrNarrowerPinsAreAcceptedButNeverWidened() {
        var pinned = profile(tlsPort: 5901)
        pinned.caPEM = pem(["QUJD", "REVG"], lineLength: 64)

        var equalReEncoded = pinned
        equalReEncoded.caPEM = pem(["REVG", "QUJD"], lineLength: 4)  // same set, re-ordered/re-wrapped
        #expect(TransportSecurity.preservesEncryption(from: pinned, to: equalReEncoded))

        var narrowed = pinned
        narrowed.caPEM = pem(["QUJD"], lineLength: 4)  // fewer anchors: stricter
        #expect(TransportSecurity.preservesEncryption(from: pinned, to: narrowed))

        var widened = pinned
        widened.caPEM = pem(["QUJD", "REVG", "R0hJ"], lineLength: 4)  // a new anchor was not pinned
        #expect(!TransportSecurity.preservesEncryption(from: pinned, to: widened))

        var replaced = pinned
        replaced.caPEM = pem(["R0hJ"], lineLength: 4)
        #expect(!TransportSecurity.preservesEncryption(from: pinned, to: replaced))
    }

    @Test func escapedOrRewrappedPEMIsEquivalent() {
        var pinned = profile(tlsPort: 5901)
        pinned.caPEM = pem(["QUJD", "REVG"], lineLength: 4)
        var escaped = pinned
        escaped.caPEM = pem(["QUJD", "REVG"], lineLength: 4, escapedNewlines: true)
        #expect(TransportSecurity.preservesEncryption(from: pinned, to: escaped))

        var crlf = pinned
        crlf.caPEM = pinned.caPEM?.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(TransportSecurity.preservesEncryption(from: pinned, to: crlf))
    }

    @Test func unreadablePinIsNeverSilentlyReplaced() {
        var previous = profile(tlsPort: 5901)
        previous.caPEM = "not a certificate"
        #expect(!TransportSecurity.preservesPinnedIdentity(from: previous, to: profile(tlsPort: 5901)))

        var same = previous
        same.caPEM = "not  a\ncertificate"
        #expect(TransportSecurity.preservesPinnedIdentity(from: previous, to: same))
    }

    @Test func hostSubjectMustSurviveReconnect() {
        var pinned = profile(tlsPort: 5901)
        pinned.hostSubject = "OU=PVE Cluster Node,O=Proxmox Virtual Environment,CN=pve1.example.com"

        var equalReordered = pinned
        equalReordered.hostSubject = "CN=pve1.example.com, ou=PVE Cluster Node , O=Proxmox Virtual Environment"
        #expect(TransportSecurity.preservesEncryption(from: pinned, to: equalReordered))

        var dropped = pinned
        dropped.hostSubject = nil
        #expect(!TransportSecurity.preservesPinnedIdentity(from: pinned, to: dropped))
        #expect(!TransportSecurity.preservesEncryption(from: pinned, to: dropped))

        var changed = pinned
        changed.hostSubject = "OU=PVE Cluster Node,O=Proxmox Virtual Environment,CN=evil.example.com"
        #expect(!TransportSecurity.preservesEncryption(from: pinned, to: changed))

        // Adding an explicit subject where the session used hostname verification is stricter.
        #expect(TransportSecurity.preservesEncryption(from: profile(tlsPort: 5901), to: pinned))
    }

    @Test func partialProfilesStillRequireThePinnedIdentity() {
        var previous = profile(port: 5900, tlsPort: 5901, secure: [.main, .inputs])
        previous.caPEM = pem(["QUJD"])
        previous.hostSubject = "CN=guest.example.invalid"

        var sameOrStronger = previous
        sameOrStronger.secureChannels = .some([.main, .inputs, .display])
        #expect(TransportSecurity.preservesEncryption(from: previous, to: sameOrStronger))

        var weakerChannels = sameOrStronger
        weakerChannels.secureChannels = .some([.main])
        #expect(!TransportSecurity.preservesEncryption(from: previous, to: weakerChannels))

        var droppedCA = sameOrStronger
        droppedCA.caPEM = nil
        #expect(!TransportSecurity.preservesEncryption(from: previous, to: droppedCA))
    }

    // MARK: Throwing helper

    @Test func requirePreservedEncryptionThrowsOnlyForDowngrades() throws {
        let encrypted = profile(tlsPort: 5901)
        try TransportSecurity.requirePreservedEncryption(from: encrypted, to: encrypted)
        try TransportSecurity.requirePreservedEncryption(from: encrypted, to: profile(tlsPort: 5902))
        try TransportSecurity.requirePreservedEncryption(
            from: profile(port: 5900), to: profile(port: 5900, tlsPort: 5901, secure: [.display]))

        #expect(throws: ReconnectSecurityError.encryptionWouldBeWeakened) {
            try TransportSecurity.requirePreservedEncryption(from: encrypted, to: profile(port: 5900))
        }
        #expect(throws: ReconnectSecurityError.encryptionWouldBeWeakened) {
            try TransportSecurity.requirePreservedEncryption(
                from: profile(port: 5900, tlsPort: 5901, secure: [.main, .inputs]),
                to: profile(port: 5900, tlsPort: 5901, secure: [.main]))
        }
    }

    @Test func throwingHelperReportsTheLostProtection() {
        var pinned = profile(tlsPort: 5901)
        pinned.caPEM = pem(["QUJD"])

        #expect(throws: ReconnectSecurityError.certificateTrustWouldBeWeakened) {
            try TransportSecurity.requirePreservedEncryption(from: pinned, to: profile(tlsPort: 5901))
        }
        #expect(throws: ReconnectSecurityError.encryptionWouldBeWeakened) {
            try TransportSecurity.requirePreservedEncryption(from: pinned, to: profile(port: 5900))
        }
        var pinnedSubject = pinned
        pinnedSubject.hostSubject = "CN=guest.example.invalid"
        #expect(throws: ReconnectSecurityError.certificateTrustWouldBeWeakened) {
            try TransportSecurity.requirePreservedEncryption(from: pinnedSubject, to: pinned)
        }
    }

    @Test func errorsAreUserVisible() {
        let encryption = ReconnectSecurityError.encryptionWouldBeWeakened
        let encryptionMessage = encryption.errorDescription ?? ""
        #expect(!encryptionMessage.isEmpty)
        #expect(encryptionMessage == encryption.localizedDescription)
        #expect(encryptionMessage.lowercased().contains("encrypt"))

        let trust = ReconnectSecurityError.certificateTrustWouldBeWeakened
        let trustMessage = trust.errorDescription ?? ""
        #expect(!trustMessage.isEmpty)
        #expect(trustMessage == trust.localizedDescription)
        #expect(trustMessage.lowercased().contains("certificate"))
    }

    // MARK: Exposure matrix

    /// Systematic table over port/TLS-port/`secure-channels` shapes. The individual cases
    /// above already cover the reconnect rule; this pins the label itself, which drives the
    /// user-facing "connect without encryption?" warning, for every combination.
    @Test(arguments: [
        (UInt16?(5900), UInt16?(nil), SecureChannels.unspecified, PlaintextExposure.unencrypted),
        (5900, nil, .all, .encrypted),  // TLS demanded but impossible: refused, not plain
        (5900, nil, .some([.main]), .unencrypted),
        (nil, 61000, .unspecified, .encrypted),
        (nil, 61000, .all, .encrypted),
        (nil, 61000, .some([.main, .inputs]), .encrypted),
        (5900, 61000, .unspecified, .encrypted),
        (5900, 61000, .all, .encrypted),
        (5900, 61000, .some([.main]),
         .partial(channels: Set(ChannelName.allCases).subtracting([.main]))),
        (5900, 61000, .some([.main, .inputs]),
         .partial(channels: Set(ChannelName.allCases).subtracting([.main, .inputs]))),
        (5900, 61000, .some(Set(ChannelName.allCases)), .encrypted),
        // No port at all (unreachable from the parser, but constructible via the public
        // initializer): every channel is refused, so nothing can travel in the clear.
        (nil, nil, .unspecified, .encrypted),
    ])
    func plaintextExposureMatrix(port: UInt16?, tlsPort: UInt16?, secure: SecureChannels,
                                 expected: PlaintextExposure) {
        var profile = ConnectionProfile(host: "guest.example.invalid")
        profile.port = port
        profile.tlsPort = tlsPort
        profile.secureChannels = secure
        #expect(profile.plaintextExposure == expected)
    }

    // MARK: Helpers

    private func profile(port: UInt16? = nil, tlsPort: UInt16? = nil,
                         secure: Set<ChannelName>? = nil) -> ConnectionProfile {
        var profile = ConnectionProfile(host: "guest.example.invalid")
        profile.port = port
        profile.tlsPort = tlsPort
        if let secure { profile.secureChannels = .some(secure) }
        return profile
    }

    /// Synthetic PEM made from arbitrary base64 bodies (never real certificate material).
    private func pem(_ bodies: [String], lineLength: Int = 4,
                     escapedNewlines: Bool = false) -> String {
        let separator = escapedNewlines ? "\\n" : "\n"
        let blocks = bodies.map { body -> String in
            var lines: [String] = []
            var index = body.startIndex
            while index < body.endIndex {
                let end = body.index(index, offsetBy: lineLength, limitedBy: body.endIndex) ?? body.endIndex
                lines.append(String(body[index..<end]))
                index = end
            }
            return (["-----BEGIN CERTIFICATE-----"] + lines + ["-----END CERTIFICATE-----"]).joined(separator: separator)
        }
        return blocks.joined(separator: separator) + separator
    }
}
