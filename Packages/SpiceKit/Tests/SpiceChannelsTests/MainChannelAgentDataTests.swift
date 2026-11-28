import Testing
@testable import SpiceChannels
import SpiceAgent
import SpiceTransport
import SpiceWire

/// Integration regression for CORE-13: an oversized `AGENT_DATA` message is dropped by the
/// main channel before the agent assembler buffers it, and the channel keeps running.
@Suite("Main channel agent data limits", .timeLimit(.minutes(1)))
struct MainChannelAgentDataTests {
    private func makeOpener(_ connector: FakeConnector) -> ChannelOpener {
        ChannelOpener(endpoint: SpiceEndpoint(host: "test", port: 5900), connector: connector,
                      encryptor: FakeEncryptor(), ticket: { Array("t".utf8) })
    }

    /// Links a main channel against the in-memory server and starts its read loop.
    private func makeMain() async throws -> (MainChannel, ServerChannel, AsyncStream<MainEvent>, Task<Void, any Error>) {
        let connector = FakeConnector()
        let opener = makeOpener(connector)
        async let serverTask: ServerChannel = ServerChannel.accept(await connector.accept())
        let connection = try await opener.open(type: .main, id: 0, connectionID: 0, channelCaps: MainChannel.capabilities)
        let server = try await serverTask
        let (events, sink) = AsyncStream<MainEvent>.makeStream()
        let main = MainChannel(connection: connection, events: sink)
        let runTask = Task { try await main.run() }
        return (main, server, events, runTask)
    }

    private func sendInit(_ server: ServerChannel) async throws -> MainEvent? {
        var initMessage = ByteWriter()
        for value: UInt32 in [1, 1, 0, 0, 0, 0, 0, 0] { initMessage.writeU32(value) }
        try await server.send(MainServerMessage.initialize.rawValue, initMessage.bytes)
        _ = try await server.expect(MainClientMessage.attachChannels.rawValue)
        return nil
    }

    private func sendName(_ server: ServerChannel, _ text: String) async throws {
        let bytes = Array(text.utf8)
        var writer = ByteWriter()
        writer.writeU32(UInt32(bytes.count))
        writer.writeBytes(bytes)
        try await server.send(MainServerMessage.name.rawValue, writer.bytes)
    }

    @Test func oversizedAgentDataIsDroppedAndTheChannelSurvives() async throws {
        let (main, server, events, runTask) = try await makeMain()
        var iterator = events.makeAsyncIterator()
        _ = try await sendInit(server)
        #expect(await iterator.next() == .initialized(sessionID: 1, mouseModes: [], currentMode: [],
                                                      agentConnected: false))

        // 64 KiB is legal for the main framing cap (8 MiB) but far above the protocol's
        // 2 KiB AGENT_DATA limit, so it must be dropped rather than fed to the assembler.
        try await server.send(MainServerMessage.agentData.rawValue, [UInt8](repeating: 0xAB, count: 64 * 1024))
        #expect(await iterator.next() == .clipboardUnavailable)

        // The main channel is still alive and keeps processing messages.
        try await sendName(server, "guest")
        #expect(await iterator.next() == .guestName("guest"))

        runTask.cancel()
        await main.close()
    }

    @Test func legalAgentChunkIsAcceptedWithoutDisablingClipboard() async throws {
        let (main, server, events, runTask) = try await makeMain()
        var iterator = events.makeAsyncIterator()
        _ = try await sendInit(server)
        _ = await iterator.next()

        // One legal partial AGENT_DATA chunk: declares a 2028-byte message, sends 500 bytes.
        var agent = ByteWriter()
        agent.writeU32(vdAgentProtocol)
        agent.writeU32(AgentMessageType.clipboard.rawValue)
        agent.writeU64(0)
        agent.writeU32(2028)
        agent.writeBytes([UInt8](repeating: 0, count: 500))
        try await server.send(MainServerMessage.agentData.rawValue, agent.bytes)

        // No `.clipboardUnavailable`: the legal chunk took the assembler path.
        try await sendName(server, "guest")
        #expect(await iterator.next() == .guestName("guest"))

        runTask.cancel()
        await main.close()
    }
}
