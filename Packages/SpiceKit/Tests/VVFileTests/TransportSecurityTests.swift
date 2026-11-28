import Foundation
import Testing
@testable import VVFile

/// A reconnect must never turn an encrypted session into a weaker one (A02).
@Suite("Reconnect transport security")
struct TransportSecurityTests {
    // MARK: Preserves encryption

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

    @Test func errorIsUserVisible() {
        let error = ReconnectSecurityError.encryptionWouldBeWeakened
        let message = error.errorDescription ?? ""
        #expect(!message.isEmpty)
        #expect(message == error.localizedDescription)
        #expect(message.lowercased().contains("encrypt"))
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
}
