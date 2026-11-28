import AppKit
import SpiceKit
import Testing
@testable import SpiceClient

/// Regression coverage for A02: no reconnect path may replace a session with a profile that
/// sends more of it in the clear or drops the pinned certificate identity. The shared rule
/// itself is unit-tested in `Packages/SpiceKit/Tests/VVFileTests/TransportSecurityTests.swift`;
/// these tests cover the app-side enforcement.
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

    // MARK: Pinned certificate identity

    @Test func reconnectThatDropsThePinnedCertificateIsRefused() {
        let controller = SessionController(profile: pinnedProfile())

        var unpinned = pinnedProfile()
        unpinned.caPEM = nil  // would fall back to system trust
        #expect(!controller.requirePreservedEncryption(for: unpinned))
        #expect(controller.phase == .ended(
            ReconnectSecurityError.certificateTrustWouldBeWeakened.localizedDescription))
        #expect(controller.endKind == .failed)
        controller.stop()
    }

    @Test func reconnectThatDropsTheExpectedSubjectIsRefused() {
        let pinned = pinnedProfile()
        let controller = SessionController(profile: pinned)

        var noSubject = pinned
        noSubject.hostSubject = nil  // would fall back to hostname verification
        #expect(!controller.requirePreservedEncryption(for: noSubject))
        #expect(controller.phase == .ended(
            ReconnectSecurityError.certificateTrustWouldBeWeakened.localizedDescription))
        controller.stop()
    }

    @Test func reEncodedPinAndReorderedSubjectAreStillAccepted() {
        let pinned = pinnedProfile()
        let controller = SessionController(profile: pinned)

        var equivalent = pinned
        equivalent.caPEM = syntheticPEM(["QUJD", "REVG"], lineLength: 64)
        equivalent.hostSubject = "CN=guest.example.invalid, O=Synthetic"
        #expect(controller.requirePreservedEncryption(for: equivalent))
        #expect(controller.phase == .connecting)
        controller.stop()
    }

    @Test func ravadaReconnectCannotDropThePinnedCertificateEither() async throws {
        let previous = pinnedProfile()
        let controller = SessionController(
            profile: previous,
            origin: .ravada(RavadaSessionOrigin(
                profile: .init(name: "Synthetic", address: "https://portal.example.invalid"),
                machineID: 42)),
            ravadaReconnect: { _ in
                var next = ConnectionProfile(host: "guest.example.invalid")
                next.tlsPort = 5901
                next.hostSubject = previous.hostSubject
                return RavadaReconnectTicket(profile: next)
            })
        controller.reconnectNow()
        try await wait { if case .ended = controller.phase { return true }; return false }
        // The Ravada branch keeps its existing error category for a weakened reconnect.
        #expect(controller.phase == .ended(RavadaBrokerError.portalRequired.localizedDescription))
        controller.stop()
    }

    // MARK: Same-window replacement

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

    // MARK: Helpers

    private func encryptedProfile() -> ConnectionProfile {
        var profile = ConnectionProfile(host: "guest.example.invalid")
        profile.tlsPort = 5901
        profile.title = "Synthetic reconnect encryption test"
        return profile
    }

    private func pinnedProfile() -> ConnectionProfile {
        var profile = encryptedProfile()
        profile.caPEM = syntheticPEM(["QUJD", "REVG"], lineLength: 4)
        profile.hostSubject = "O=Synthetic,CN=guest.example.invalid"
        return profile
    }

    /// Synthetic PEM made from arbitrary base64 bodies (never real certificate material).
    private func syntheticPEM(_ bodies: [String], lineLength: Int) -> String {
        let blocks = bodies.map { body -> String in
            var lines: [String] = []
            var index = body.startIndex
            while index < body.endIndex {
                let end = body.index(index, offsetBy: lineLength, limitedBy: body.endIndex) ?? body.endIndex
                lines.append(String(body[index..<end]))
                index = end
            }
            return (["-----BEGIN CERTIFICATE-----"] + lines + ["-----END CERTIFICATE-----"])
                .joined(separator: "\n")
        }
        return blocks.joined(separator: "\n") + "\n"
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Reconnect did not reach the expected state")
        throw RavadaBrokerError.timedOut
    }
}
