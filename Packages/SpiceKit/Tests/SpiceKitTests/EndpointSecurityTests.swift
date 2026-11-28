import Foundation
import Testing
@testable import SpiceKit

private let testCA = try! String(contentsOf: URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/tls/test-server.pem"), encoding: .utf8)

/// Audit finding 2: supplied trust settings must be honoured or rejected, never weakened.
@Suite("Endpoint security configuration")
struct EndpointSecurityTests {
    private func profile(ca: String? = nil, subject: String? = nil) -> ConnectionProfile {
        var profile = ConnectionProfile(host: "pve")
        profile.tlsPort = 61000
        profile.caPEM = ca
        profile.hostSubject = subject
        return profile
    }

    @Test func validSettingsAreKept() throws {
        let endpoint = try SpiceSession.endpoint(for: profile(ca: testCA, subject: "OU=PVE Cluster Node,O=Proxmox,CN=pve"))
        #expect(endpoint.trustAnchors.count == 1)
        #expect(endpoint.hostSubject?.count == 3)
    }

    @Test func unreadableCAIsRejected() {
        #expect(throws: TransportError.self) {
            try SpiceSession.endpoint(for: profile(ca: "-----BEGIN CERTIFICATE-----\n!!!\n-----END CERTIFICATE-----"))
        }
        #expect(throws: TransportError.self) { try SpiceSession.endpoint(for: profile(ca: "not a pem")) }
        // One good certificate followed by a broken one: the whole CA setting is rejected.
        let mixed = testCA + "\n-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
        #expect(throws: TransportError.self) { try SpiceSession.endpoint(for: profile(ca: mixed)) }
    }

    @Test func unreadableSubjectIsRejected() {
        #expect(throws: TransportError.self) { try SpiceSession.endpoint(for: profile(subject: "no-equals")) }
    }

    @Test func sessionWithBadSettingsFailsInsteadOfConnecting() async {
        let session = SpiceSession(profile: profile(subject: "garbage"))
        await session.connect()
        var states: [SessionState] = []
        for await event in session.events {
            if case .state(let state) = event { states.append(state) }
            if case .state(.disconnected) = event { break }
        }
        guard case .disconnected(let failure?) = states.last else {
            Issue.record("expected a failure, got \(states)")
            return
        }
        #expect(failure.message.contains("security settings"))
    }

    // MARK: - Secure-channel translation

    /// Independent oracle: `ChannelName` (the `.vv` names) → `ChannelType` (the wire enum).
    private static let channelTypeByName: [ChannelName: ChannelType] = [
        .main: .main, .display: .display, .inputs: .inputs, .cursor: .cursor,
        .playback: .playback, .record: .record, .smartcard: .smartcard,
        .usbredir: .usbredir, .port: .port, .webdav: .webdav,
    ]

    /// CORE-10 regression: every `secure-channels` name must survive translation to a
    /// `ChannelType`. A name the mapping forgets would silently become plaintext when both
    /// ports are offered, so the translation must stay exhaustive.
    @Test func everySecureChannelNameMapsToItsChannelType() throws {
        var profile = ConnectionProfile(host: "pve")
        profile.tlsPort = 61000
        profile.secureChannels = .some(Set(ChannelName.allCases))
        let endpoint = try SpiceSession.endpoint(for: profile)
        guard case .some(let secured) = endpoint.secureChannels else {
            Issue.record("expected a per-channel secure list, got \(endpoint.secureChannels)")
            return
        }
        #expect(Self.channelTypeByName.count == ChannelName.allCases.count,
                "a new ChannelName case must be added to this test's oracle")
        #expect(secured.count == ChannelName.allCases.count,
                "\(ChannelName.allCases.count) names must map to \(ChannelName.allCases.count) types")
        for (name, type) in Self.channelTypeByName {
            #expect(secured.contains(type), "\(name) must translate to \(type)")
        }
        #expect(!secured.contains(.tunnel), "no .vv name maps to the tunnel channel")
    }

    @Test func tlsPortsAndSecureChannelsSurviveTranslation() throws {
        var profile = ConnectionProfile(host: "pve")
        profile.port = 5900
        profile.tlsPort = 61000
        profile.secureChannels = .some([.main, .inputs])
        let endpoint = try SpiceSession.endpoint(for: profile)
        #expect(endpoint.port == 5900)
        #expect(endpoint.tlsPort == 61000)
        let mainRoute = try endpoint.route(for: .main)
        #expect(mainRoute.port == 61000 && mainRoute.useTLS)
        let inputsRoute = try endpoint.route(for: .inputs)
        #expect(inputsRoute.port == 61000 && inputsRoute.useTLS)
        let displayRoute = try endpoint.route(for: .display)
        #expect(displayRoute.port == 5900 && !displayRoute.useTLS)
    }

    @Test func unspecifiedAndAllSecureChannelSettingsArePreserved() throws {
        var profile = ConnectionProfile(host: "pve")
        profile.tlsPort = 61000
        #expect(try SpiceSession.endpoint(for: profile).secureChannels == .unspecified)
        profile.secureChannels = .all
        #expect(try SpiceSession.endpoint(for: profile).secureChannels == .all)
    }

    @Test func proxiedOpaqueTargetAndPortsAreTranslatedVerbatim() throws {
        var profile = ConnectionProfile(host: "pvespiceproxy:token:101:pve1::opaque")
        profile.tlsPort = 61000
        profile.proxy = ProxyEndpoint(host: "2001:db8::1", port: 3128)
        let endpoint = try SpiceSession.endpoint(for: profile)
        #expect(endpoint.host == "pvespiceproxy:token:101:pve1::opaque")
        #expect(endpoint.proxy == SpiceEndpoint.Proxy(host: "2001:db8::1", port: 3128))
        #expect(endpoint.trustAnchors.isEmpty)
        #expect(endpoint.hostSubject == nil)
    }

    /// Translation must not invent a TLS port: a profile that demands TLS but only offers a
    /// plain port still refuses the channel instead of downgrading it.
    @Test func translatedEndpointStillRefusesADowngrade() throws {
        var profile = ConnectionProfile(host: "pve")
        profile.port = 5900
        profile.secureChannels = .all
        let endpoint = try SpiceSession.endpoint(for: profile)
        #expect(endpoint.tlsPort == nil)
        #expect(throws: TransportError.self) { try endpoint.route(for: .main) }
    }
}
