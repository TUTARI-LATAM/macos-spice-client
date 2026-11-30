import Foundation
import Testing
import SpiceKit

/// Session-level folder-sharing integration: channel link selection, the public
/// state/events API, pending folder selection and failure isolation.
/// Everything is synthetic and in memory (no guest, ticket or network).
@Suite("Folder sharing session", .timeLimit(.minutes(1)))
struct FolderSharingTests {
    // MARK: - Synthetic channel server

    /// What the synthetic server does when the session links the webdav channel.
    private enum WebDAVLinkPlan: Sendable {
        case none
        case accept
        case reject
    }

    private struct Fixture {
        let session: SpiceSession
        let connector: Connector
        let main: ServerChannel
        let webdav: ServerChannel?
        let recorder: SessionStateRecorder
    }

    private func withFixture(channelList: [(type: ChannelType, id: UInt8)],
                             webdav plan: WebDAVLinkPlan,
                             beforeConnect: (SpiceSession) async -> Void = { _ in },
                             operation: (Fixture) async throws -> Void) async throws {
        let connector = Connector()
        var profile = ConnectionProfile(host: "folder.example.invalid")
        profile.port = 5900
        let session = SpiceSession(profile: profile, connector: connector, encryptor: Encryptor())
        let recorder = SessionStateRecorder()
        let recorderTask = Task {
            for await event in session.events { await recorder.record(event) }
        }
        await beforeConnect(session)
        async let mainAccepted = ServerChannel.accept(await connector.accept())
        await session.connect()
        do {
            let main = try await mainAccepted
            var initialize = ByteWriter()
            for value: UInt32 in [77, 0, 1, 1, 1, 1000, 0, 0] { initialize.writeU32(value) }
            try await main.send(MainServerMessage.initialize.rawValue, initialize.bytes)
            _ = try await main.expect(MainClientMessage.attachChannels.rawValue)

            let webdavTask: Task<ServerChannel?, any Error>?
            switch plan {
            case .none:
                webdavTask = nil
            case .accept:
                webdavTask = Task { () -> ServerChannel? in
                    try await ServerChannel.accept(await connector.accept())
                }
            case .reject:
                webdavTask = Task { () -> ServerChannel? in
                    _ = try await ServerChannel.reject(await connector.accept())
                    return nil
                }
            }

            var list = ByteWriter()
            list.writeU32(UInt32(channelList.count))
            for entry in channelList {
                list.writeU8(entry.type.rawValue)
                list.writeU8(entry.id)
            }
            try await main.send(MainServerMessage.channelsList.rawValue, list.bytes)
            await recorder.waitForConnected()
            let webdav = try await webdavTask?.value
            let fixture = Fixture(session: session, connector: connector, main: main,
                                  webdav: webdav, recorder: recorder)
            do {
                try await operation(fixture)
            } catch {
                await session.disconnect()
                recorderTask.cancel()
                throw error
            }
            await session.disconnect()
            recorderTask.cancel()
        } catch {
            await session.disconnect()
            recorderTask.cancel()
            throw error
        }
    }

    private func makeFolder(_ text: String = "shared folder contents") throws -> TempFolder {
        let folder = try TempFolder()
        try folder.write("hello.txt", Array(text.utf8))
        return folder
    }

    private func portInitPayload(opened: Bool) -> [UInt8] {
        let nameBytes = Array(WebDAVChannel.standardPortName.utf8) + [0]
        var writer = ByteWriter()
        writer.writeU32(UInt32(nameBytes.count))
        writer.writeBytes(nameBytes)
        writer.writeU8(opened ? 1 : 0)
        return writer.bytes
    }

    private func nextFolderState(_ iterator: inout AsyncStream<FolderSharingEvent>.Iterator,
                                 _ expected: FolderSharingState) async -> Bool {
        while let event = await iterator.next() {
            if case .state(let state) = event, state == expected { return true }
        }
        return false
    }

    private func nextAvailability(_ iterator: inout AsyncStream<FolderSharingEvent>.Iterator,
                                  _ expected: Bool) async -> Bool {
        while let event = await iterator.next() {
            if case .availability(let available) = event, available == expected { return true }
        }
        return false
    }

    /// The recorder consumes `SessionEvent`s on its own task; wait for it to catch up
    /// instead of racing it.
    private func waitForSessionState(_ recorder: SessionStateRecorder, _ expected: SessionState) async -> Bool {
        for _ in 0..<2000 {
            if await recorder.lastState == expected { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await recorder.lastState == expected
    }

    // MARK: - Tests

    @Test func serverWithoutWebDAVChannelReportsUnavailableAndFinishesEvents() async throws {
        try await withFixture(channelList: [], webdav: .none) { fixture in
            #expect(await fixture.session.folderSharingAvailability() == false)
            #expect(await fixture.session.folderSharingState() == .unavailable)
            #expect(await waitForSessionState(fixture.recorder, .connected))

            var events = fixture.session.folderSharingEvents.makeAsyncIterator()
            let availability = await events.next()
            #expect(availability == .availability(false))
            let state = await events.next()
            #expect(state == .state(.unavailable))

            let folder = try makeFolder()
            #expect(await fixture.session.setSharedFolder(folder.url) == false)

            await fixture.session.disconnect()
            var sawClosed = false
            while let event = await events.next() {
                if event == .state(.closed) { sawClosed = true }
            }
            #expect(sawClosed, "folder-sharing events must publish the terminal state and finish")
            #expect(await fixture.session.folderSharingState() == .closed)
        }
    }

    @Test func linkedChannelPortStatesAndFolderServing() async throws {
        try await withFixture(channelList: [(type: .webdav, id: 2)], webdav: .accept) { fixture in
            let webdav = try #require(fixture.webdav)
            #expect(await fixture.session.folderSharingAvailability())
            #expect(await fixture.session.folderSharingState() == .waitingForGuest)
            var events = fixture.session.folderSharingEvents.makeAsyncIterator()
            let availability = await events.next()
            #expect(availability == .availability(true))
            let waiting = await events.next()
            #expect(waiting == .state(.waitingForGuest))

            // PORT_INIT opened = 0: linked, but the guest daemon is not running yet.
            try await webdav.send(PortServerMessage.initialize.rawValue, portInitPayload(opened: false))
            #expect(await nextFolderState(&events, .waitingForGuest))

            // The daemon starts: PORT_EVENT OPENED without reconnecting the session.
            try await webdav.send(PortServerMessage.event.rawValue, [PortEventKind.opened.rawValue])
            #expect(await nextFolderState(&events, .ready))
            #expect(await fixture.session.folderSharingState() == .ready)

            let folder = try makeFolder()
            #expect(await fixture.session.setSharedFolder(folder.url))
            try await sendMuxed(webdav, clientID: 41,
                                data: Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8))
            let response = try await readMuxedResponse(webdav, clientID: 41)
            #expect(String(decoding: response, as: UTF8.self).hasSuffix("shared folder contents"))

            // The daemon stops: clients are dropped and the state returns to waiting,
            // while the VDI session stays connected.
            try await webdav.send(PortServerMessage.event.rawValue, [PortEventKind.closed.rawValue])
            #expect(await nextFolderState(&events, .waitingForGuest))
            #expect(await waitForSessionState(fixture.recorder, .connected))
        }
    }

    @Test func dataBeforePortInitImpliesOpenedAndIsServed() async throws {
        try await withFixture(channelList: [(type: .webdav, id: 0)], webdav: .accept) { fixture in
            let webdav = try #require(fixture.webdav)
            var events = fixture.session.folderSharingEvents.makeAsyncIterator()
            #expect(await nextAvailability(&events, true))

            let folder = try makeFolder("early data")
            #expect(await fixture.session.setSharedFolder(folder.url))
            // No PORT_INIT/PORT_EVENT: the data itself opens the port.
            try await sendMuxed(webdav, clientID: 7,
                                data: Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8))
            #expect(await nextFolderState(&events, .ready))
            let response = try await readMuxedResponse(webdav, clientID: 7)
            #expect(String(decoding: response, as: UTF8.self).hasSuffix("early data"))
            #expect(await waitForSessionState(fixture.recorder, .connected))
        }
    }

    @Test func folderSelectedBeforeChannelLinksIsApplied() async throws {
        let folder = try makeFolder("pending folder")
        try await withFixture(channelList: [(type: .webdav, id: 1)], webdav: .accept,
                              beforeConnect: { session in
            // The app can call this immediately after creating the session.
            let applied = await session.setSharedFolder(folder.url)
            #expect(applied == false, "no channel is linked before connect()")
        }) { fixture in
            let webdav = try #require(fixture.webdav)
            var events = fixture.session.folderSharingEvents.makeAsyncIterator()
            #expect(await nextAvailability(&events, true))

            // The pending folder was applied when the channel linked, so serving works
            // as soon as the daemon opens the port.
            try await webdav.send(PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
            #expect(await nextFolderState(&events, .ready))
            try await sendMuxed(webdav, clientID: 1,
                                data: Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8))
            let response = try await readMuxedResponse(webdav, clientID: 1)
            #expect(String(decoding: response, as: UTF8.self).hasSuffix("pending folder"))
        }
    }

    @Test func webdavLinkFailureDoesNotFailTheSession() async throws {
        try await withFixture(channelList: [(type: .webdav, id: 0)], webdav: .reject) { fixture in
            #expect(await waitForSessionState(fixture.recorder, .connected))
            #expect(await fixture.session.folderSharingAvailability() == false)
            #expect(await fixture.session.folderSharingState() == .unavailable)
            let folder = try makeFolder()
            #expect(await fixture.session.setSharedFolder(folder.url) == false)

            var events = fixture.session.folderSharingEvents.makeAsyncIterator()
            let availability = await events.next()
            #expect(availability == .availability(false))
            let state = await events.next()
            #expect(state == .state(.unavailable))
        }
    }

    @Test func onlyOneWebDAVChannelIsLinkedAndPortChannelsAreIgnored() async throws {
        // Two webdav entries (ids are server-chosen) and an unknown plain port entry.
        try await withFixture(channelList: [(type: .webdav, id: 0), (.webdav, id: 1), (.port, id: 0)],
                              webdav: .accept) { fixture in
            #expect(await fixture.connector.createdStreamCount() == 2,
                    "main + exactly one webdav channel; unknown SPICE_CHANNEL_PORT is not linked")
            #expect(await fixture.session.folderSharingAvailability())
        }
    }

    @Test func channelEndingOnItsOwnKeepsTheSessionConnected() async throws {
        try await withFixture(channelList: [(type: .webdav, id: 0)], webdav: .accept) { fixture in
            let webdav = try #require(fixture.webdav)
            var events = fixture.session.folderSharingEvents.makeAsyncIterator()
            #expect(await nextAvailability(&events, true))

            // SPICE_MSG_DISCONNECTING on the webdav channel: drop the channel only.
            var disconnecting = ByteWriter()
            disconnecting.writeU64(0)
            disconnecting.writeU32(0)
            try await webdav.send(BaseServerMessage.disconnecting.rawValue, disconnecting.bytes)

            #expect(await nextAvailability(&events, false))
            #expect(await nextFolderState(&events, .unavailable))
            #expect(await fixture.session.folderSharingAvailability() == false)
            #expect(await waitForSessionState(fixture.recorder, .connected),
                    "a webdav channel failure must never end the SPICE session")
        }
    }

    // MARK: - Synthetic link/MUX helpers

    private func sendMuxed(_ server: ServerChannel, clientID: Int64, data: [UInt8]) async throws {
        for payload in WebDAVMux.encodeFrames(clientID: clientID, data: data) {
            try await server.send(SpiceVMCMessage.data.rawValue, payload)
        }
    }

    /// Reads mux frames for `clientID` until the engine closes the guest connection.
    private func readMuxedResponse(_ server: ServerChannel, clientID: Int64) async throws -> [UInt8] {
        var decoder = WebDAVMuxDecoder()
        var data: [UInt8] = []
        while true {
            let message = try await server.receive()
            guard message.type == SpiceVMCMessage.data.rawValue else { continue }
            for frame in try decoder.feed(message.payload) where frame.clientID == clientID {
                if frame.isEOF { return data }
                data.append(contentsOf: frame.data)
            }
        }
    }
}

// MARK: - Synthetic link layer

private struct Encryptor: TicketEncryptor {
    func encrypt(_ plaintext: [UInt8], subjectPublicKeyInfo: [UInt8]) throws -> [UInt8] {
        [UInt8](repeating: 7, count: 128)
    }
}

private actor Connector: StreamConnector {
    private var streams: [MemoryByteStream] = []
    private var waiter: CheckedContinuation<MemoryByteStream, Never>?
    private var created = 0

    nonisolated func connect(to endpoint: SpiceEndpoint, route: SpiceEndpoint.Route) async throws -> any SpiceByteStream {
        let (client, server) = await MemoryByteStream.pair()
        await enqueue(server)
        return client
    }

    private func enqueue(_ stream: MemoryByteStream) {
        created += 1
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: stream)
        } else {
            streams.append(stream)
        }
    }

    func accept() async -> MemoryByteStream {
        if !streams.isEmpty { return streams.removeFirst() }
        return await withCheckedContinuation { waiter = $0 }
    }

    func createdStreamCount() -> Int { created }
}

/// Server side of one SPICE channel link plus mini-header messages.
private struct ServerChannel: Sendable {
    let stream: MemoryByteStream
    var type: ChannelType = .main
    var connectionID: UInt32 = 0

    /// Completes a successful link handshake; returns the requested channel type.
    static func accept(_ stream: MemoryByteStream) async throws -> ServerChannel {
        let header = try LinkHeader(decoding: try await stream.receive(exactly: LinkHeader.size))
        let body = try await stream.receive(exactly: Int(header.bodySize))
        var reader = ByteReader(body)
        let connectionID = try reader.readU32()
        let type = ChannelType(rawValue: try reader.readU8()) ?? .main

        var reply = ByteWriter()
        reply.writeU32(0)
        reply.writeBytes([UInt8](repeating: 0, count: 162))
        reply.writeU32(1)
        reply.writeU32(1)
        reply.writeU32(4 + 162 + 12)
        reply.writeU32(CapabilitySet(bits: [0, 1, 3]).words[0])
        reply.writeU32(0)

        var out = ByteWriter()
        out.writeU32(spiceMagic)
        out.writeU32(2)
        out.writeU32(2)
        out.writeU32(UInt32(reply.count))
        out.writeBytes(reply.bytes)
        try await stream.send(out.bytes)
        _ = try await stream.receive(exactly: 4)   // auth mechanism
        _ = try await stream.receive(exactly: 128) // RSA-encrypted ticket
        try await stream.send([0, 0, 0, 0])
        return ServerChannel(stream: stream, type: type, connectionID: connectionID)
    }

    /// Rejects the link with `SPICE_LINK_ERR_ERROR`.
    static func reject(_ stream: MemoryByteStream) async throws -> ChannelType {
        let header = try LinkHeader(decoding: try await stream.receive(exactly: LinkHeader.size))
        let body = try await stream.receive(exactly: Int(header.bodySize))
        var reader = ByteReader(body)
        _ = try reader.readU32()
        let type = ChannelType(rawValue: try reader.readU8()) ?? .main
        var reply = ByteWriter()
        reply.writeU32(LinkError.error.rawValue)
        var out = ByteWriter()
        out.writeU32(spiceMagic)
        out.writeU32(2)
        out.writeU32(2)
        out.writeU32(UInt32(reply.count))
        out.writeBytes(reply.bytes)
        try await stream.send(out.bytes)
        return type
    }

    func send(_ type: UInt16, _ payload: [UInt8]) async throws {
        try await stream.send(SpiceMessage(type: type, payload: payload).encode())
    }

    func receive() async throws -> SpiceMessage {
        let header = try MiniHeader(decoding: try await stream.receive(exactly: MiniHeader.size))
        return SpiceMessage(type: header.type, payload: try await stream.receive(exactly: Int(header.size)))
    }

    func expect(_ type: UInt16) async throws -> SpiceMessage {
        while true {
            let message = try await receive()
            if message.type == type { return message }
        }
    }
}

/// Single consumer of `session.events`: records state values and signals `.connected`.
private actor SessionStateRecorder {
    private var states: [SessionState] = []
    private var connectedWaiter: CheckedContinuation<Void, Never>?
    private var isConnected = false

    func record(_ event: SessionEvent) {
        guard case .state(let state) = event else { return }
        states.append(state)
        guard state == .connected, !isConnected else { return }
        isConnected = true
        if let waiter = connectedWaiter {
            connectedWaiter = nil
            waiter.resume()
        }
    }

    func waitForConnected() async {
        if isConnected { return }
        await withCheckedContinuation { continuation in
            if isConnected { continuation.resume() } else { connectedWaiter = continuation }
        }
    }

    var lastState: SessionState? { states.last }
}

/// Temporary directory with automatic cleanup.
private final class TempFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("spice-webdav-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func write(_ relativePath: String, _ bytes: [UInt8]) throws {
        let file = url.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(bytes).write(to: file)
    }
}
