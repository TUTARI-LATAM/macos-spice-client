import Foundation
import Synchronization
import Testing
import VNC
@testable import Proxmox

/// Tests for the native VNC console transport: the `vncproxy` response model, the
/// `vncwebsocket` URL/auth request and the WebSocket byte-stream buffering. No test
/// contacts a real Proxmox server or VNC server.
@Suite("Proxmox VNC console", .serialized)
struct ProxmoxVNCConsoleTests {
    private let secret = "5f0e6c6e-2a3b-4c5d-8e9f-0a1b2c3d4e5f"

    private func makeClient() throws -> ProxmoxClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProxmoxTestURLProtocol.self]
        let server = ProxmoxServer(name: "test", host: "pve.example.com", tokenID: "root@pam!spice")
        return try ProxmoxClient(server: server, secret: secret, sessionConfiguration: configuration)
    }

    private func proxy(port: Int = 5900, ticket: String = "PVEVNC:secret-ticket",
                       password: String? = nil) -> ProxmoxVNCProxy {
        ProxmoxVNCProxy(port: port, ticket: ticket, password: password,
                        certificate: "-----BEGIN CERTIFICATE-----\n", user: "root@pam")
    }

    private func vipPath(_ vmid: Int) -> String {
        "/api2/json/nodes/pve-node1/qemu/\(vmid)/vncproxy"
    }

    // MARK: vncProxy request/response

    @Test func vncProxyPostsWebsocketFormAndParsesTheTicket() async throws {
        let path = vipPath(801)
        ProxmoxStubRouter.shared.install(.init(status: 200, json: #"""
        {"data":{"port":"5901","ticket":"PVEVNC:abc123","cert":"cert-pem","user":"root@pam"}}
        """#), forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        let parsed = try await client.vncProxy(node: "pve-node1", vmid: 801)

        let request = try #require(ProxmoxStubRouter.shared.requests(forPath: path).first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization")
            == "PVEAPIToken=root@pam!spice=\(secret)")
        let fields = try #require(ProxmoxTestURLProtocol.formFields(of: request))
        #expect(fields["websocket"] == "1")
        #expect(parsed.port == 5901)
        #expect(parsed.ticket == "PVEVNC:abc123")
        #expect(parsed.password == nil)
        #expect(parsed.certificate == "cert-pem")
        #expect(parsed.user == "root@pam")
        // Legacy fallback: ticket prefix before the first ':'.
        #expect(parsed.vncPassword == "PVEVNC")
    }

    @Test func vncProxyPrefersTheExplicitPasswordAndAcceptsNumericPort() async throws {
        let path = vipPath(802)
        ProxmoxStubRouter.shared.install(.init(status: 200, json: #"""
        {"data":{"port":5999,"ticket":"PVEVNC:abc123","password":"eightchr"}}
        """#), forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        let parsed = try await client.vncProxy(node: "pve-node1", vmid: 802)
        #expect(parsed.port == 5999)
        #expect(parsed.vncPassword == "eightchr")
    }

    @Test func vncProxyWithoutColonUsesTheWholeTicketAsLegacyPassword() {
        let parsed = ProxmoxVNCProxy(port: 5900, ticket: "abcdefgh")
        #expect(parsed.vncPassword == "abcdefgh")
    }

    @Test func vncProxyRejectsOutOfRangePortsMissingTicketsAndOversizedFields() throws {
        #expect(throws: ProxmoxError.self) {
            try ProxmoxClient.vncProxy(from: ["port": 5900, "ticket": ""])
        }
        #expect(throws: ProxmoxError.self) {
            try ProxmoxClient.vncProxy(from: ["port": 5900])
        }
        #expect(throws: ProxmoxError.self) {
            try ProxmoxClient.vncProxy(from: ["port": 5899, "ticket": "t"])
        }
        #expect(throws: ProxmoxError.self) {
            try ProxmoxClient.vncProxy(from: ["port": 6000, "ticket": "t"])
        }
        #expect(throws: ProxmoxError.self) {
            try ProxmoxClient.vncProxy(from: ["port": "not-a-port", "ticket": "t"])
        }
        #expect(throws: ProxmoxError.self) {
            try ProxmoxClient.vncProxy(from: ["port": 5900,
                                              "ticket": String(repeating: "t", count: 5000)])
        }
        // Never leaks the secrets in a description.
        let description = String(describing: self.proxy(ticket: "PVEVNC:topsecret", password: "hunter2"))
        #expect(!description.contains("topsecret"))
        #expect(!description.contains("hunter2"))
        #expect(description.contains("<redacted>"))
    }

    @Test func vncProxySurfacesPermissionErrors() async throws {
        let path = vipPath(803)
        ProxmoxStubRouter.shared.install(
            .init(status: 403, json: #"{"data":null,"message":"Permission check failed (VM.Console)"}"#),
            forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        do {
            _ = try await client.vncProxy(node: "pve-node1", vmid: 803)
            Issue.record("expected .forbidden")
        } catch let ProxmoxError.forbidden(message) {
            #expect(message.contains("VM.Console"))
        }
    }

    // MARK: WebSocket URL and auth

    @Test func webSocketURLTargetsTheAPIPortWithTheVNCProxyPortInTheQuery() throws {
        let client = try makeClient()
        let proxy = self.proxy(port: 5927, ticket: "PVEVNC:abc+/=&")
        let url = try client.vncWebSocketURL(node: "pve-node1", vmid: 804, proxy: proxy)

        #expect(url.scheme == "wss")
        #expect(url.host == "pve.example.com")
        #expect(url.port == 8006) // API port, not the QEMU VNC port
        #expect(url.path == "/api2/json/nodes/pve-node1/qemu/804/vncwebsocket")
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        // The ticket is percent-encoded exactly once; no reserved character can split it.
        #expect(components.percentEncodedQuery
            == "port=5927&vncticket=PVEVNC%3Aabc%2B%2F%3D%26")
        let items = try #require(components.queryItems)
        #expect(items.first { $0.name == "port" }?.value == "5927")
        #expect(items.first { $0.name == "vncticket" }?.value == "PVEVNC:abc+/=&")
    }

    @Test func webSocketRequestCarriesTheAPITokenHeader() throws {
        let client = try makeClient()
        let request = try client.vncWebSocketRequest(node: "pve-node1", vmid: 805, proxy: proxy())
        #expect(request.value(forHTTPHeaderField: "Authorization")
            == "PVEAPIToken=root@pam!spice=\(secret)")
        #expect(request.url?.scheme == "wss")
        #expect(request.httpMethod == "GET")
    }

    @Test func webSocketURLCannotInjectAPathOrUseAnInvalidPort() throws {
        let client = try makeClient()
        #expect(throws: ProxmoxError.self) {
            _ = try client.vncWebSocketURL(node: "../cluster", vmid: 1, proxy: self.proxy())
        }
        #expect(throws: ProxmoxError.self) {
            _ = try client.vncWebSocketURL(node: "pve-node1", vmid: 1,
                                           proxy: self.proxy(port: 22, ticket: "t"))
        }
        #expect(throws: ProxmoxError.self) {
            _ = try client.vncWebSocketURL(node: "pve-node1", vmid: 1,
                                           proxy: self.proxy(ticket: ""))
        }
    }

    @Test func webSocketURLKeepsIPv6BracketsOutOfTheHostComponent() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProxmoxTestURLProtocol.self]
        let server = ProxmoxServer(name: "test", host: "[fd00::1]", tokenID: "root@pam!spice")
        let client = try ProxmoxClient(server: server, secret: secret, sessionConfiguration: configuration)
        let url = try client.vncWebSocketURL(node: "pve-node1", vmid: 806, proxy: proxy())
        #expect(url.host == "fd00::1")
        #expect(url.port == 8006)
    }

    // MARK: WebSocket byte-stream buffering

    /// Splits frames into RFB-sized reads, including a read spanning two frames and a
    /// frame carrying three messages.
    @Test func readExactlyHandlesSplitAndCoalescedFrames() async throws {
        let transport = FakeWebSocketTransport()
        let stream = VNCWebSocketStream(transport: transport)
        transport.feed(Data([1, 2, 3]))
        transport.feed(Data([4, 5, 6, 7]))

        // A read spanning both frames, then a read that consumes a coalesced frame.
        #expect(try await stream.readExactly(5) == Data([1, 2, 3, 4, 5]))
        transport.feed(Data([8, 9, 10]))
        #expect(try await stream.readExactly(5) == Data([6, 7, 8, 9, 10]))
        await stream.close()
    }

    @Test func readExactlyWaitsForTheNextFrame() async throws {
        let transport = FakeWebSocketTransport()
        let stream = VNCWebSocketStream(transport: transport)
        transport.feed(Data([1, 2]))
        let read = Task { () throws -> Data in
            try await stream.readExactly(4)
        }
        // Nothing more is buffered yet; deliver the rest from another task.
        let feed = Task {
            try await Task.sleep(for: .milliseconds(20))
            transport.feed(Data([3, 4, 5]))
        }
        #expect(try await read.value == Data([1, 2, 3, 4]))
        try await feed.value
        await stream.close()
    }

    @Test func writesBecomeBinaryFramesInOrder() async throws {
        let transport = FakeWebSocketTransport()
        let stream = VNCWebSocketStream(transport: transport)
        try await stream.write(Data([1, 2, 3]))
        try await stream.write(Data([4]))
        #expect(transport.sentFrames() == [Data([1, 2, 3]), Data([4])])
        await stream.close()
    }

    @Test func closeUnblocksAPendingReaderAndIsIdempotent() async throws {
        let transport = FakeWebSocketTransport()
        let stream = VNCWebSocketStream(transport: transport)
        let read = Task { () -> VNCStreamError? in
            do { _ = try await stream.readExactly(1); return nil }
            catch let error as VNCStreamError { return error }
            catch { return nil }
        }
        try await Task.sleep(for: .milliseconds(20))
        await stream.close()
        let readError = await read.value
        #expect(readError == .closed)
        await stream.close()
        do {
            _ = try await stream.readExactly(1)
            Issue.record("expected closed")
        } catch let error as VNCStreamError {
            #expect(error == .closed)
        }
        do {
            try await stream.write(Data([9]))
            Issue.record("expected closed")
        } catch let error as VNCStreamError {
            #expect(error == .closed)
        }
    }

    @Test func peerEndOfStreamMapsToEndOfStream() async throws {
        let transport = FakeWebSocketTransport()
        let stream = VNCWebSocketStream(transport: transport)
        transport.endOfStream()
        do {
            _ = try await stream.readExactly(1)
            Issue.record("expected endOfStream")
        } catch let error as VNCStreamError {
            #expect(error == .endOfStream)
        }
        await stream.close()
    }

    @Test func anOversizedFrameEndsTheStreamInsteadOfBufferingIt() async throws {
        let transport = FakeWebSocketTransport()
        let stream = VNCWebSocketStream(transport: transport, maxMessageBytes: 16)
        transport.feed(Data(repeating: 0x41, count: 17))
        do {
            _ = try await stream.readExactly(1)
            Issue.record("expected endOfStream")
        } catch let error as VNCStreamError {
            #expect(error == .endOfStream)
        }
        await stream.close()
    }

    @Test func theTransportIsResumedOnceWhenTheStreamIsCreated() {
        let transport = FakeWebSocketTransport()
        _ = VNCWebSocketStream(transport: transport)
        #expect(transport.resumeCount() == 1)
    }
}

/// Fake transport for the WebSocket buffering tests. State is `Mutex`-protected, like
/// the production trust delegate that needs shared mutable state.
final class FakeWebSocketTransport: VNCWebSocketStream.Transport, @unchecked Sendable {
    private struct State {
        var resumeCount = 0
        var sent: [Data] = []
        var incoming: [Data] = []
        var waiters: [CheckedContinuation<Data, any Error>] = []
        var cancelled = false
        var ended = false
    }

    private let state = Mutex(State())

    func resume() {
        state.withLock { $0.resumeCount += 1 }
    }

    func sendBinary(_ data: Data) async throws {
        let cancelled = state.withLock { state -> Bool in
            if !state.cancelled { state.sent.append(data) }
            return state.cancelled
        }
        if cancelled { throw VNCStreamError.closed }
    }

    func receiveBinary() async throws -> Data {
        enum Immediate {
            case data(Data)
            case failure
        }
        return try await withCheckedThrowingContinuation { continuation in
            let immediate: Immediate? = state.withLock { state in
                if state.cancelled { return .failure }
                if !state.incoming.isEmpty { return .data(state.incoming.removeFirst()) }
                if state.ended { return .failure }
                state.waiters.append(continuation)
                return nil
            }
            switch immediate {
            case .data(let data):
                continuation.resume(returning: data)
            case .failure:
                continuation.resume(throwing: VNCStreamError.endOfStream)
            case nil:
                break
            }
        }
    }

    func cancel() {
        let waiters = state.withLock { state -> [CheckedContinuation<Data, any Error>] in
            state.cancelled = true
            let waiters = state.waiters
            state.waiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume(throwing: VNCStreamError.closed) }
    }

    // MARK: Test hooks

    func feed(_ data: Data) {
        let waiter = state.withLock { state -> CheckedContinuation<Data, any Error>? in
            guard !state.cancelled, !state.ended else { return nil }
            if !state.waiters.isEmpty { return state.waiters.removeFirst() }
            state.incoming.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    func endOfStream() {
        let waiters = state.withLock { state -> [CheckedContinuation<Data, any Error>] in
            state.ended = true
            let waiters = state.waiters
            state.waiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume(throwing: VNCStreamError.endOfStream) }
    }

    func sentFrames() -> [Data] { state.withLock { $0.sent } }
    func resumeCount() -> Int { state.withLock { $0.resumeCount } }
}
