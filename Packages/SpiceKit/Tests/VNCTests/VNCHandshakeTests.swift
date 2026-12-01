import Foundation
import Testing
@testable import VNC

@Suite("RFB handshake")
struct VNCHandshakeTests {
    @Test("3.8 + None connects and configures the client format, encodings and first update")
    func connects38None() async throws {
        let (session, events, stream) = try await startSession(TestServer.handshake38None())

        guard case let .connected(info) = try await requireEvent(events) else {
            Issue.record("expected .connected first")
            return
        }
        #expect(info.protocolVersion == .v3_8)
        #expect(info.securityType == .none)
        #expect(info.width == 4)
        #expect(info.height == 3)
        #expect(info.serverName == "test-vnc")
        #expect(info.pixelFormat == .bgra32)
        #expect(info.shared)

        let chunks = await stream.writtenChunks()
        #expect(chunks.count == 6)
        #expect(chunks.first == Data("RFB 003.008\n".utf8))
        #expect(chunks.count > 1 && chunks[1] == Data([RFBSecurityType.none.rawValue]))
        #expect(chunks.count > 2 && chunks[2] == Data([1]))
        if chunks.count > 3 {
            #expect(chunks[3] == RFBMessages.setPixelFormat(.bgra32))
        }
        if chunks.count > 4 {
            #expect(chunks[4] == RFBMessages.setEncodings(RFBEncoding.requested))
        }
        if chunks.count > 5 {
            #expect(chunks[5] == RFBMessages.framebufferUpdateRequest(incremental: false, x: 0, y: 0, width: 4, height: 3))
        }

        await session.close()
    }

    @Test("3.3 + None uses the 3.3 security word and skips SecurityResult")
    func connects33None() async throws {
        let (session, events, stream) = try await startSession(TestServer.handshake33None())

        guard case let .connected(info) = try await requireEvent(events) else {
            Issue.record("expected .connected first")
            return
        }
        #expect(info.protocolVersion == .v3_3)
        #expect(info.securityType == .none)

        let chunks = await stream.writtenChunks()
        #expect(chunks.count == 5)
        #expect(chunks.first == Data("RFB 003.003\n".utf8))
        #expect(chunks.count > 1 && chunks[1] == Data([1])) // ClientInit only; no type reply

        await session.close()
    }

    @Test("3.8 + VNC Authentication sends the DES response for the challenge")
    func connects38VncAuthentication() async throws {
        var serverBytes = TestServer.version()
        serverBytes.append(TestServer.securityList([RFBSecurityType.vncAuthentication.rawValue]))
        serverBytes.append(TestServer.challenge)
        serverBytes.append(TestServer.securityResult(0))
        serverBytes.append(TestServer.serverInit())

        let configuration = VNCConfiguration(password: "password")
        let (session, events, stream) = try await startSession(serverBytes, configuration: configuration)

        guard case let .connected(info) = try await requireEvent(events) else {
            Issue.record("expected .connected first")
            return
        }
        #expect(info.securityType == .vncAuthentication)

        let chunks = await stream.writtenChunks()
        #expect(chunks.count == 7)
        #expect(chunks.count > 1 && chunks[1] == Data([RFBSecurityType.vncAuthentication.rawValue]))
        // Known vector: password "password", challenge 00..0f, DES ECB, bit-reversed key.
        let expectedResponse = Data([
            0xB8, 0x66, 0x92, 0x41, 0x25, 0xC8, 0xEE, 0xBB,
            0x9D, 0xEB, 0xC1, 0xDB, 0x61, 0xC5, 0x38, 0xE2,
        ])
        #expect(chunks.count > 2 && chunks[2] == expectedResponse)

        await session.close()
    }

    @Test("3.3 + VNC Authentication reads the security result")
    func connects33VncAuthentication() async throws {
        var serverBytes = TestServer.version("RFB 003.003\n")
        serverBytes.append(TestServer.securityType33(UInt32(RFBSecurityType.vncAuthentication.rawValue)))
        serverBytes.append(TestServer.challenge)
        serverBytes.append(TestServer.securityResult(0))
        serverBytes.append(TestServer.serverInit())

        let (session, events, stream) = try await startSession(
            serverBytes,
            configuration: VNCConfiguration(password: "password")
        )
        guard case let .connected(info) = try await requireEvent(events) else {
            Issue.record("expected .connected first")
            return
        }
        #expect(info.protocolVersion == .v3_3)
        #expect(info.securityType == .vncAuthentication)
        let chunks = await stream.writtenChunks()
        #expect(chunks.count == 6) // version, DES response, ClientInit, SetPixelFormat, SetEncodings, request
        #expect(chunks.first == Data("RFB 003.003\n".utf8))
        await session.close()
    }

    @Test("handshake works when the server bytes arrive one at a time")
    func splitReads() async throws {
        let bytes = TestServer.handshake38None(width: 8, height: 6)
        let chunks = bytes.map { Data([$0]) }
        let stream = VNCInMemoryByteStream(chunks: chunks)
        let session = VNCSession(configuration: VNCConfiguration(), stream: stream)
        let events = try await session.start()
        guard case let .connected(info) = try await requireEvent(events) else {
            Issue.record("expected .connected first")
            return
        }
        #expect(info.width == 8)
        #expect(info.height == 6)
        await session.close()
    }

    @Test("VNC Authentication failure surfaces the server reason (3.8)")
    func authenticationFailure() async throws {
        var serverBytes = TestServer.version()
        serverBytes.append(TestServer.securityList([RFBSecurityType.vncAuthentication.rawValue]))
        serverBytes.append(TestServer.challenge)
        serverBytes.append(TestServer.securityResult(1, reason: "bad password"))
        serverBytes.append(TestServer.serverInit())

        let stream = VNCInMemoryByteStream(input: serverBytes)
        let session = VNCSession(configuration: VNCConfiguration(password: "wrong"), stream: stream)
        do {
            _ = try await session.start()
            Issue.record("expected authentication failure")
        } catch let error as VNCError {
            #expect(error == .authenticationFailed(reason: "bad password"))
        }
        #expect(await stream.isClosed)
    }

    @Test("server refusal reason is reported when no security type is offered")
    func serverRefusal() async throws {
        var serverBytes = TestServer.version()
        serverBytes.append(Data([0]))
        let reason = Data("no authentication available".utf8)
        var writer = RFBByteWriter()
        writer.writeU32(UInt32(reason.count))
        writer.writeData(reason)
        serverBytes.append(writer.data)

        let stream = VNCInMemoryByteStream(input: serverBytes)
        let session = VNCSession(configuration: VNCConfiguration(), stream: stream)
        do {
            _ = try await session.start()
            Issue.record("expected server refusal")
        } catch let error as VNCError {
            #expect(error == .serverRefused(reason: "no authentication available"))
        }
    }

    @Test("unsupported security types are rejected with the offered list")
    func unsupportedSecurityTypes() async throws {
        var serverBytes = TestServer.version()
        serverBytes.append(TestServer.securityList([5, 16]))
        let stream = VNCInMemoryByteStream(input: serverBytes)
        let session = VNCSession(configuration: VNCConfiguration(), stream: stream)
        do {
            _ = try await session.start()
            Issue.record("expected unsupported security types")
        } catch let error as VNCError {
            #expect(error == .unsupportedSecurityTypes([5, 16]))
        }
    }

    @Test("VNC Authentication without a password fails before sending credentials")
    func authenticationRequired() async throws {
        var serverBytes = TestServer.version()
        serverBytes.append(TestServer.securityList([RFBSecurityType.vncAuthentication.rawValue]))
        let stream = VNCInMemoryByteStream(input: serverBytes)
        let session = VNCSession(configuration: VNCConfiguration(), stream: stream)
        do {
            _ = try await session.start()
            Issue.record("expected authenticationRequired")
        } catch let error as VNCError {
            #expect(error == .authenticationRequired)
        }
    }

    @Test("an empty password is never used for VNC Authentication")
    func emptyPasswordRejected() async throws {
        var serverBytes = TestServer.version()
        serverBytes.append(TestServer.securityList([RFBSecurityType.vncAuthentication.rawValue]))
        let stream = VNCInMemoryByteStream(input: serverBytes)
        let session = VNCSession(configuration: VNCConfiguration(password: ""), stream: stream)
        do {
            _ = try await session.start()
            Issue.record("expected authenticationRequired")
        } catch let error as VNCError {
            #expect(error == .authenticationRequired)
        }
    }

    @Test("oversized ServerInit dimensions are rejected before allocation")
    func oversizedFramebuffer() async throws {
        var serverBytes = TestServer.version()
        serverBytes.append(TestServer.securityList([RFBSecurityType.none.rawValue]))
        serverBytes.append(TestServer.securityResult(0))
        serverBytes.append(TestServer.serverInit(width: 20_000, height: 10))
        let stream = VNCInMemoryByteStream(input: serverBytes)
        let session = VNCSession(configuration: VNCConfiguration(), stream: stream)
        do {
            _ = try await session.start()
            Issue.record("expected framebufferTooLarge")
        } catch let error as VNCError {
            #expect(error == .framebufferTooLarge(width: 20_000, height: 10))
        }
    }

    @Test("invalid protocol version framing is rejected")
    func invalidProtocolVersion() async throws {
        let stream = VNCInMemoryByteStream(input: Data("NOT RFB 3.8!\n".utf8))
        let session = VNCSession(configuration: VNCConfiguration(), stream: stream)
        do {
            _ = try await session.start()
            Issue.record("expected invalidProtocolVersion")
        } catch let error as VNCError {
            guard case .invalidProtocolVersion = error else {
                Issue.record("unexpected error \(error)")
                return
            }
        }
    }

    @Test("RFB 3.8 from a newer server negotiates down to 3.8")
    func negotiation() {
        #expect(RFBProtocolVersion.negotiate(forServerVersion: RFBProtocolVersion(major: 3, minor: 889)) == .v3_8)
        #expect(RFBProtocolVersion.negotiate(forServerVersion: .v3_8) == .v3_8)
        #expect(RFBProtocolVersion.negotiate(forServerVersion: .v3_7) == .v3_7)
        #expect(RFBProtocolVersion.negotiate(forServerVersion: RFBProtocolVersion(major: 3, minor: 5)) == .v3_3)
        #expect(RFBProtocolVersion.negotiate(forServerVersion: .v3_3) == .v3_3)
        #expect(RFBProtocolVersion.negotiate(forServerVersion: RFBProtocolVersion(major: 3, minor: 2)) == nil)
        #expect(RFBProtocolVersion.negotiate(forServerVersion: RFBProtocolVersion(major: 4, minor: 0)) == .v3_8)
    }

    @Test("ProtocolVersion wire encoding round-trips")
    func protocolVersionWire() throws {
        for version in RFBProtocolVersion.supported {
            #expect(version.wireData.count == 12)
            #expect(try RFBProtocolVersion.decode(version.wireData) == version)
        }
        #expect(RFBProtocolVersion.v3_8.wireString == "RFB 003.008\n")
        #expect(throws: RFBDecodingError.self) {
            try RFBProtocolVersion.decode(Data("RFB 003.008".utf8))
        }
        #expect(throws: RFBDecodingError.self) {
            try RFBProtocolVersion.decode(Data("RFB 003.00x\n".utf8))
        }
    }

    @Test("security type selection prefers VNC auth with a password, else None")
    func securitySelection() throws {
        #expect(try RFBSecurityNegotiation.select(offered: [1, 2], hasPassword: true) == .vncAuthentication)
        #expect(try RFBSecurityNegotiation.select(offered: [1, 2], hasPassword: false) == .none)
        #expect(try RFBSecurityNegotiation.select(offered: [2], hasPassword: true) == .vncAuthentication)
        #expect(throws: VNCError.self) {
            try RFBSecurityNegotiation.select(offered: [2], hasPassword: false)
        }
        #expect(throws: VNCError.self) {
            try RFBSecurityNegotiation.select(offered: [5, 16], hasPassword: true)
        }
    }
}
