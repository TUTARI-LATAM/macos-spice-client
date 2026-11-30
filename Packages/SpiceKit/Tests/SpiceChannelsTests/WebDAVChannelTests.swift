import Foundation
import Testing
@testable import SpiceChannels
import SpiceTransport
import SpiceWire
@testable import WebDAV

/// Single-threaded clock used to drive the engine's idle/head deadlines; the
/// channel/engine serialize all access.
private final class ChannelTestClock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_700_000_000)
}

/// Unit tests for `WebDAVChannel`: port state machine, mux framing/demux, engine
/// wiring and the bounded output path. All I/O is in memory (no network).
@Suite("WebDAV channel", .timeLimit(.minutes(1)))
struct WebDAVChannelTests {
    // MARK: - Harness

    private struct Harness {
        let channel: WebDAVChannel
        /// Test side of the channel's byte stream (the "server").
        let client: MemoryByteStream
        let connection: ChannelConnection
        let runTask: Task<Void, any Error>
        let events: AsyncStream<WebDAVChannelEvent>
    }

    private func makeHarness(stream: (client: MemoryByteStream, server: any SpiceByteStream)? = nil,
                             id: UInt8 = 0,
                             clock: ChannelTestClock? = nil,
                             timeoutSweepInterval: Duration = .seconds(5)) async -> Harness {
        let pair: (client: MemoryByteStream, server: any SpiceByteStream)
        if let stream {
            pair = stream
        } else {
            let (client, server) = await MemoryByteStream.pair()
            pair = (client, server)
        }
        let connection = ChannelConnection(type: .webdav, id: id, stream: pair.server,
                                           serverCaps: CapabilitySet())
        let (events, sink) = AsyncStream<WebDAVChannelEvent>.makeStream(bufferingPolicy: .unbounded)
        let channel = WebDAVChannel(
            id: id, connection: connection, events: sink,
            timeoutSweepInterval: timeoutSweepInterval,
            serverFactory: { root, policy in
                guard let clock else {
                    return WebDAVServerCore(root: root, policy: policy)
                }
                return WebDAVServerCore(root: root, policy: policy, clock: { clock.date })
            })
        let runTask = Task { try await channel.run() }
        return Harness(channel: channel, client: pair.client, connection: connection,
                       runTask: runTask, events: events)
    }

    private func stop(_ harness: Harness) async {
        await harness.channel.close()
        _ = await harness.runTask.result
    }

    private func send(_ harness: Harness, _ type: UInt16, _ payload: [UInt8]) async throws {
        try await harness.client.send(SpiceMessage(type: type, payload: payload).encode())
    }

    /// Sends one mux frame's bytes as `SPICEVMC_DATA` messages.
    private func sendMux(_ harness: Harness, clientID: Int64, data: [UInt8]) async throws {
        for payload in WebDAVMux.encodeFrames(clientID: clientID, data: data) {
            try await send(harness, SpiceVMCMessage.data.rawValue, payload)
        }
    }

    private func sendEOF(_ harness: Harness, clientID: Int64) async throws {
        try await sendMux(harness, clientID: clientID, data: [])
    }

    private func receive(_ harness: Harness) async throws -> SpiceMessage {
        let header = try MiniHeader(decoding: try await harness.client.receive(exactly: MiniHeader.size))
        let payload = try await harness.client.receive(exactly: Int(header.size))
        return SpiceMessage(type: header.type, payload: payload)
    }

    private func portInitPayload(name: String = WebDAVChannel.standardPortName,
                                 opened: Bool) -> [UInt8] {
        let nameBytes = Array(name.utf8) + [0]
        var writer = ByteWriter()
        writer.writeU32(UInt32(nameBytes.count))
        writer.writeBytes(nameBytes)
        writer.writeU8(opened ? 1 : 0)
        return writer.bytes
    }

    private func portEventPayload(_ kind: PortEventKind) -> [UInt8] { [kind.rawValue] }

    // MARK: - Event/state helpers

    private func waitForState(_ iterator: inout AsyncStream<WebDAVChannelEvent>.Iterator,
                              _ expected: WebDAVChannelState) async -> Bool {
        while let event = await iterator.next() {
            if case .state(let state) = event, state == expected { return true }
        }
        return false
    }

    private func waitForClientCount(_ iterator: inout AsyncStream<WebDAVChannelEvent>.Iterator,
                                    _ expected: Int) async -> Bool {
        while let event = await iterator.next() {
            if case .clientCount(let count) = event, count == expected { return true }
        }
        return false
    }

    private func waitForError(_ iterator: inout AsyncStream<WebDAVChannelEvent>.Iterator) async -> String? {
        while let event = await iterator.next() {
            if case .error(let message) = event { return message }
        }
        return nil
    }

    // MARK: - Port state machine

    @Test func portInitUnopenedWaitsThenOpenedServes() async throws {
        let harness = await makeHarness(id: 3)
        var events = harness.events.makeAsyncIterator()

        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: false))
        #expect(await waitForState(&events, .waitingForGuest))
        #expect(await harness.channel.state == .waitingForGuest)
        #expect(await harness.channel.usesStandardPortName)
        #expect(await harness.channel.advertisedPortName == WebDAVChannel.standardPortName)

        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.opened))
        #expect(await waitForState(&events, .ready))
        #expect(await harness.channel.state == .ready)

        // A second OPENED is a no-op (no extra spurious state).
        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.opened))
        #expect(await harness.channel.state == .ready)

        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.closed))
        #expect(await waitForState(&events, .waitingForGuest))
        #expect(await harness.channel.state == .waitingForGuest)

        // BREAK is handled like CLOSED.
        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.opened))
        #expect(await waitForState(&events, .ready))
        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.break))
        #expect(await waitForState(&events, .waitingForGuest))

        await stop(harness)
        #expect(await harness.channel.state == .closed)
    }

    @Test func nonStandardPortNameIsAccepted() async throws {
        let harness = await makeHarness()
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue,
                       portInitPayload(name: "org.example.other-port", opened: true))
        #expect(await waitForState(&events, .ready))
        #expect(await harness.channel.advertisedPortName == "org.example.other-port")
        #expect(await harness.channel.usesStandardPortName == false)
        await stop(harness)
    }

    @Test func malformedPortInitClosesOnlyTheChannel() async throws {
        let harness = await makeHarness()
        var events = harness.events.makeAsyncIterator()
        // Name size 4 but only 2 name bytes and no terminator/opened byte.
        try await send(harness, PortServerMessage.initialize.rawValue, [4, 0, 0, 0, 0x41, 0x42])
        #expect(await waitForError(&events) != nil)
        switch await harness.runTask.result {
        case .success: Issue.record("malformed PORT_INIT must close the webdav channel")
        case .failure: break
        }
        #expect(await harness.channel.state == .closed)
    }

    // MARK: - Engine wiring (mux in → HTTP out → mux out)

    @Test func httpGetBeforePortInitIsServed() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", Array("hello webdav".utf8))
        let harness = await makeHarness()
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()

        // No PORT_INIT: receiving data implies the port opened.
        let request = Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        try await sendMux(harness, clientID: 7, data: request)
        #expect(await waitForState(&events, .ready))
        #expect(await harness.channel.state == .ready)

        let response = try await readResponse(harness, clientID: 7)
        #expect(response.ended)
        let text = String(decoding: response.data, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK"))
        #expect(text.hasSuffix("hello webdav"))
        #expect(await harness.channel.connectedClientCount == 0, "Connection: close ends the guest client")
        await stop(harness)
    }

    @Test func dataWithoutFolderIsRefusedWithEOF() async throws {
        let harness = await makeHarness()
        var events = harness.events.makeAsyncIterator()
        try await sendMux(harness, clientID: 5,
                          data: Array("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        #expect(await waitForState(&events, .ready))
        // The channel answers with a zero-length mux frame instead of buffering a request
        // it cannot serve (no folder selected).
        let response = try await readResponse(harness, clientID: 5)
        #expect(response.ended)
        #expect(response.data.isEmpty)
        #expect(await harness.channel.connectedClientCount == 0)
        await stop(harness)
    }

    @Test func eofFrameClosesTheGuestClient() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", Array("x".utf8))
        let harness = await makeHarness()
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        // Keep-alive GET: the guest client stays connected after the response.
        let request = Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n".utf8)
        try await sendMux(harness, clientID: 9, data: request)
        let response = try await readResponseHead(harness, clientID: 9)
        #expect(!response.ended)
        #expect(response.data.starts(with: Array("HTTP/1.1 200 OK".utf8)))
        #expect(await harness.channel.connectedClientCount == 1)
        #expect(await waitForClientCount(&events, 1))

        try await sendEOF(harness, clientID: 9)
        #expect(await waitForClientCount(&events, 0))
        #expect(await harness.channel.connectedClientCount == 0)
        await stop(harness)
    }

    @Test func largeResponseIsServedInSplitMuxFrames() async throws {
        let folder = try TempFolder()
        let contents = (0..<(200 * 1024)).map { UInt8($0 % 251) }
        try folder.write("blob.bin", contents)
        let harness = await makeHarness()
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        let request = Array("GET /blob.bin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        try await sendMux(harness, clientID: 12, data: request)
        let response = try await readResponse(harness, clientID: 12)
        #expect(response.ended)
        #expect(response.largestFramePayload == WebDAVFrame.maxPayloadBytes,
                "a 64 KiB engine chunk must be split across uint16-sized mux frames")
        let headerEnd = try #require(httpHeaderEnd(response.data))
        let body = Array(response.data[(headerEnd + 4)...])
        #expect(body == contents)
        await stop(harness)
    }

    @Test func largeResponseBackpressurePreservesTheStream() async throws {
        // Larger than the per-client outbound budget: the channel must pause the
        // engine (`needsDrain`) and resume it as the writer drains, without losing or
        // reordering a byte.
        let folder = try TempFolder()
        let contents = (0..<(600 * 1024)).map { UInt8(($0 &* 37) % 241) }
        try folder.write("big.bin", contents)
        let harness = await makeHarness()
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        try await sendMux(harness, clientID: 33,
                          data: Array("GET /big.bin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8))
        let response = try await readResponse(harness, clientID: 33)
        #expect(response.ended)
        let headerEnd = try #require(httpHeaderEnd(response.data))
        #expect(Array(response.data[(headerEnd + 4)...]) == contents)
        await stop(harness)
    }

    @Test func portCloseDropsGuestClientsAndReturnsWaiting() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", Array("one".utf8))
        let harness = await makeHarness()
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        let keepAlive = Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n".utf8)
        try await sendMux(harness, clientID: 3, data: keepAlive)
        _ = try await readResponseHead(harness, clientID: 3)
        #expect(await harness.channel.connectedClientCount == 1)

        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.closed))
        #expect(await waitForClientCount(&events, 0))
        #expect(await waitForState(&events, .waitingForGuest))
        #expect(await harness.channel.connectedClientCount == 0)

        // The engine survives: reopening the port serves a fresh guest connection.
        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.opened))
        #expect(await waitForState(&events, .ready))
        try await sendMux(harness, clientID: 4,
                          data: Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8))
        let response = try await readResponse(harness, clientID: 4)
        #expect(String(decoding: response.data, as: UTF8.self).hasSuffix("one"))
        await stop(harness)
    }

    @Test func clearRootClosesGuestClientsWithEOF() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", Array("payload".utf8))
        let harness = await makeHarness()
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        let keepAlive = Array("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n".utf8)
        try await sendMux(harness, clientID: 21, data: keepAlive)
        _ = try await readResponseHead(harness, clientID: 21)
        #expect(await harness.channel.connectedClientCount == 1)

        await harness.channel.clearRoot()
        let eof = try await readUntilEOF(harness, clientID: 21)
        #expect(eof)
        #expect(await harness.channel.connectedClientCount == 0)
        await stop(harness)
    }

    // The engine sweeps deadlines on `receive` itself, so these tests target the
    // silent-guest case the channel's own monitor exists for.

    @Test func silentPartialHeadIsClosedByTheTimeoutMonitor() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", Array("A".utf8))
        let clock = ChannelTestClock()
        let harness = await makeHarness(clock: clock, timeoutSweepInterval: .milliseconds(20))
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        try await sendMux(harness, clientID: 61, data: Array("GET /a.txt HTTP/1.1\r\nHo".utf8))
        #expect(await waitForClientCount(&events, 1))
        clock.date = clock.date.addingTimeInterval(WebDAVLimit.requestHeadTimeout + 1)

        let response = try await readResponse(harness, clientID: 61)
        #expect(response.ended)
        #expect(String(decoding: response.data, as: UTF8.self).contains("HTTP/1.1 408"))
        #expect(await harness.channel.connectedClientCount == 0)
        await stop(harness)
    }

    @Test func idleKeepAliveClientIsClosedByTheTimeoutMonitor() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", Array("A".utf8))
        let clock = ChannelTestClock()
        let harness = await makeHarness(clock: clock, timeoutSweepInterval: .milliseconds(20))
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        let keepAlive = Array("GET /a.txt HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n".utf8)
        try await sendMux(harness, clientID: 62, data: keepAlive)
        _ = try await readResponseHead(harness, clientID: 62)
        #expect(await waitForClientCount(&events, 1))
        clock.date = clock.date.addingTimeInterval(WebDAVLimit.idleTimeout + 1)

        #expect(try await readUntilEOF(harness, clientID: 62))
        #expect(await harness.channel.connectedClientCount == 0)
        await stop(harness)
    }

    // MARK: - Hostile input / failure isolation

    @Test func compressedDataClosesOnlyTheChannel() async throws {
        let harness = await makeHarness()
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))
        // LZ4 was never advertised for this channel.
        try await send(harness, SpiceVMCMessage.compressedData.rawValue, [0, 1, 2, 3])
        #expect(await waitForError(&events) != nil)
        switch await harness.runTask.result {
        case .success: Issue.record("compressed data must close the webdav channel")
        case .failure: break
        }
        #expect(await harness.channel.state == .closed)
    }

    @Test func oversizedDataMessageClosesOnlyTheChannel() async throws {
        let harness = await makeHarness()
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        // One SPICE message above the webdav channel's 1 MiB cap: `ChannelConnection`
        // rejects it before buffering, and only this optional channel goes away.
        try await send(harness, SpiceVMCMessage.data.rawValue,
                       [UInt8](repeating: 0xAB, count: 1024 * 1024 + 1))
        #expect(await waitForError(&events) != nil)
        switch await harness.runTask.result {
        case .success: Issue.record("an oversized SPICE message must close the webdav channel")
        case .failure: break
        }
        #expect(await harness.channel.state == .closed)
    }

    @Test func stalledGuestDoesNotBlockTheReceiveLoop() async throws {
        let folder = try TempFolder()
        let contents = (0..<(300 * 1024)).map { UInt8($0 % 239) }
        try folder.write("blob.bin", contents)
        let gate = Gate()
        let (client, server) = await MemoryByteStream.pair()
        let harness = await makeHarness(stream: (client, GatedStream(base: server, gate: gate)))
        await harness.channel.setRoot(folder.url, policy: .readOnly)
        var events = harness.events.makeAsyncIterator()
        try await send(harness, PortServerMessage.initialize.rawValue, portInitPayload(opened: true))
        #expect(await waitForState(&events, .ready))

        // The writer's first send blocks on the gate; the request produces more output
        // than the bounded queue holds.
        let request = Array("GET /blob.bin HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
        try await sendMux(harness, clientID: 2, data: request)
        try await Task.sleep(for: .milliseconds(20))
        #expect(await harness.channel.state == .ready)

        // A port event must still be processed while the guest is not reading.
        try await send(harness, PortServerMessage.event.rawValue, portEventPayload(.closed))
        #expect(await waitForState(&events, .waitingForGuest))
        #expect(await harness.channel.state == .waitingForGuest)

        await gate.open()
        await stop(harness)
    }

    // MARK: - Mux/HTTP response helpers

    private struct CollectedResponse {
        let data: [UInt8]
        let ended: Bool
        let largestFramePayload: Int
    }

    /// Reads mux frames until the guest connection ends (`.end` or an EOF frame).
    private func readResponse(_ harness: Harness, clientID: Int64) async throws -> CollectedResponse {
        var decoder = WebDAVMuxDecoder()
        var data: [UInt8] = []
        var largest = 0
        while true {
            let message = try await receive(harness)
            guard message.type == SpiceVMCMessage.data.rawValue else { continue }
            for frame in try decoder.feed(message.payload) where frame.clientID == clientID {
                if frame.isEOF { return CollectedResponse(data: data, ended: true, largestFramePayload: largest) }
                largest = max(largest, frame.data.count)
                data.append(contentsOf: frame.data)
            }
        }
    }

    /// Reads one complete keep-alive response (head + Content-Length body).
    private func readResponseHead(_ harness: Harness, clientID: Int64) async throws -> CollectedResponse {
        var decoder = WebDAVMuxDecoder()
        var data: [UInt8] = []
        var largest = 0
        while true {
            let message = try await receive(harness)
            guard message.type == SpiceVMCMessage.data.rawValue else { continue }
            for frame in try decoder.feed(message.payload) where frame.clientID == clientID {
                if frame.isEOF { return CollectedResponse(data: data, ended: true, largestFramePayload: largest) }
                largest = max(largest, frame.data.count)
                data.append(contentsOf: frame.data)
                if let headerEnd = httpHeaderEnd(data) {
                    let length = httpContentLength(data, headerEnd: headerEnd)
                    if data.count >= headerEnd + 4 + length {
                        return CollectedResponse(data: data, ended: false, largestFramePayload: largest)
                    }
                }
            }
        }
    }

    /// Reads until a zero-length mux frame for `clientID` arrives.
    private func readUntilEOF(_ harness: Harness, clientID: Int64) async throws -> Bool {
        var decoder = WebDAVMuxDecoder()
        while true {
            let message = try await receive(harness)
            guard message.type == SpiceVMCMessage.data.rawValue else { continue }
            for frame in try decoder.feed(message.payload) where frame.clientID == clientID {
                if frame.isEOF { return true }
            }
        }
    }

    /// Index just past the CRLFCRLF terminating an HTTP head, if present.
    private func httpHeaderEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        var index = 0
        while index <= bytes.count - 4 {
            if bytes[index] == 0x0D, bytes[index + 1] == 0x0A,
               bytes[index + 2] == 0x0D, bytes[index + 3] == 0x0A {
                return index
            }
            index += 1
        }
        return nil
    }

    private func httpContentLength(_ bytes: [UInt8], headerEnd: Int) -> Int {
        let head = String(decoding: bytes[..<headerEnd], as: UTF8.self)
        for line in head.split(separator: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { continue }
            return Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        return 0
    }
}

// MARK: - Test streams and folder fixture

/// Lets the test hold the writer's sends until it explicitly opens the gate.
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

/// A byte stream whose sends block until the gate opens (models a stalled guest).
private struct GatedStream: SpiceByteStream {
    let base: MemoryByteStream
    let gate: Gate

    func send(_ bytes: [UInt8]) async throws {
        await gate.wait()
        try await base.send(bytes)
    }

    func receive(exactly count: Int) async throws -> [UInt8] {
        try await base.receive(exactly: count)
    }

    func close() async {
        await base.close()
    }
}

/// Temporary directory with automatic cleanup.
private final class TempFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("spice-webdav-channel-\(UUID().uuidString)", isDirectory: true)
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
