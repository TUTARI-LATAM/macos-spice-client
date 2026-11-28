import AppKit
import SpiceKit
import Testing
@testable import SpiceClient

/// Regression coverage for A02: no reconnect path may replace a session with a profile that
/// sends more of it in the clear. The shared rule itself is unit-tested in
/// `Packages/SpiceKit/Tests/VVFileTests/TransportSecurityTests.swift`; these tests cover the
/// app-side enforcement.
@MainActor
struct SessionReconnectEncryptionTests {
    @Test func weakenedReconnectEndsTheSessionWithAVisibleError() {
        let controller = SessionController(profile: encryptedProfile())
        var plain = encryptedProfile()
        plain.port = 5900
        plain.tlsPort = nil

        #expect(!controller.requirePreservedEncryption(for: plain))
        #expect(controller.phase == .ended(ReconnectSecurityError.encryptionWouldBeWeakened.localizedDescription))
        #expect(controller.endKind == .failed)
        controller.stop()
    }

    @Test func partiallyEncryptedReconnectCannotExposeMoreChannels() {
        var previous = ConnectionProfile(host: "guest.example.invalid")
        previous.port = 5900
        previous.tlsPort = 5901
        previous.secureChannels = .some([.main, .inputs])
        let controller = SessionController(profile: previous)

        var weaker = previous
        weaker.secureChannels = .some([.main])
        #expect(!controller.requirePreservedEncryption(for: weaker))
        controller.stop()
    }

    @Test func equalOrStrongerReconnectProfileIsAccepted() {
        let controller = SessionController(profile: encryptedProfile())
        var stronger = encryptedProfile()
        stronger.secureChannels = .all

        #expect(controller.requirePreservedEncryption(for: stronger))
        #expect(controller.phase == .connecting)
        controller.stop()
    }

    @Test func sameWindowReplaceRefusesAWeakerTransport() throws {
        let manager = SessionWindowManager.shared
        let title = "Synthetic encryption \(UUID().uuidString)"
        var profile = ConnectionProfile(host: "guest.example.invalid")
        profile.tlsPort = 5901
        profile.title = title
        #expect(manager.openSession(profile))
        let window = try #require(NSApp.windows.first { $0.title == title })
        defer { window.close() }
        let old = try #require(manager.controller(for: window))

        var plain = profile
        plain.port = 5900
        plain.tlsPort = nil
        manager.replace(old, with: plain, context: .init(attempt: 1, carryOver: .init(), lastFailure: nil))

        #expect(manager.controller(for: window) === old, "the weaker session must not replace the window's controller")
        #expect(old.phase == .ended(ReconnectSecurityError.encryptionWouldBeWeakened.localizedDescription))
        #expect(old.endKind == .failed)
    }

    private func encryptedProfile() -> ConnectionProfile {
        var profile = ConnectionProfile(host: "guest.example.invalid")
        profile.tlsPort = 5901
        profile.title = "Synthetic reconnect encryption test"
        return profile
    }
}
