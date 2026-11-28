import Testing
@testable import SpiceChannels
import SpiceTransport
import SpiceWire

/// Regression tests for the hostile-input bounds added for CORE-03/SEC-02: per-channel
/// message caps and the session-wide in-flight payload budget. Every test acts as a server
/// that declares a huge message in the 6-byte mini-header only, so a pass means the client
/// rejected the message before buffering the body.
@Suite("Channel message limits")
struct ChannelMessageLimitsTests {
    /// A server sends only the mini-header declaring `size` bytes, then nothing.
    private func declaredOnly(_ type: ChannelType, size: UInt32) async throws -> ChannelError? {
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: type, id: 0, stream: client, serverCaps: CapabilitySet(bits: []))
        try await server.send(MiniHeader(type: 101, size: size).encode())
        do {
            _ = try await connection.nextMessage()
            return nil
        } catch let error as ChannelError {
            return error
        }
    }

    @Test func perChannelCapsAreProportional() {
        #expect(ChannelConnection.maxMessageSize(for: .display) == 128 * 1024 * 1024)
        // Everything else must stay well below the display budget a server can ask for.
        for type in ChannelType.allCases where type != .display {
            #expect(ChannelConnection.maxMessageSize(for: type) < 32 * 1024 * 1024, "\(type)")
        }
        // Small protocol messages get small caps.
        #expect(ChannelConnection.maxMessageSize(for: .inputs) <= 64 * 1024)
        #expect(ChannelConnection.maxMessageSize(for: .playback) <= 1024 * 1024)
        #expect(ChannelConnection.maxMessageSize(for: .record) <= 1024 * 1024)
        #expect(ChannelConnection.maxMessageSize(for: .smartcard) >= VSCMessage.maxPayload)
        // The smartcard cap must cover one maximal VSC payload plus its header.
        #expect(ChannelConnection.maxMessageSize(for: .smartcard) < 1024 * 1024)
        // A cursor shape is at most 512×512 BGRA = 1 MiB of pixels plus the header.
        #expect(ChannelConnection.maxMessageSize(for: .cursor) >= 1024 * 1024)
        #expect(ChannelConnection.maxMessageSize(for: .cursor) < 4 * 1024 * 1024)
        // Main carries 2 KiB AGENT_DATA chunks and a small channel list.
        #expect(ChannelConnection.maxMessageSize(for: .main) >= 2 * 1024)
        #expect(ChannelConnection.maxMessageSize(for: .main) < 32 * 1024 * 1024)
        // usbredir carries at most 4 MiB transfers; the cap covers framing and lz4 bodies.
        #expect(ChannelConnection.maxMessageSize(for: .usbredir) >= 4 * 1024 * 1024)
        #expect(ChannelConnection.maxMessageSize(for: .usbredir) < 32 * 1024 * 1024)
    }

    @Test func everyChannelRejectsItsDeclaredOversizeBeforeBuffering() async throws {
        for type in ChannelType.allCases {
            let cap = ChannelConnection.maxMessageSize(for: type)
            let error = try await declaredOnly(type, size: cap + 1)
            #expect(error == .messageTooLarge(cap + 1), "\(type)")
        }
    }

    @Test func aLegalSizedMessageStillDelivers() async throws {
        // Sanity check: the caps are limits, not a blanket rejection.
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .inputs, id: 0, stream: client, serverCaps: CapabilitySet(bits: []))
        let payload = [UInt8](repeating: 0x42, count: 9)
        try await server.send(SpiceMessage(type: 999, payload: payload).encode())
        let message = try await connection.nextMessage()
        #expect(message.payload == payload)
        await connection.messageHandled()
        await connection.close()
    }

    @Test func sharedBudgetRejectsTheSecondMessageAndReleasesAfterHandling() async throws {
        let budget = ChannelMemoryBudget(capacity: 1000)
        let (clientA, serverA) = await MemoryByteStream.pair()
        let (clientB, serverB) = await MemoryByteStream.pair()
        let a = ChannelConnection(type: .main, id: 0, stream: clientA, serverCaps: CapabilitySet(bits: []),
                                  memoryBudget: budget)
        let b = ChannelConnection(type: .cursor, id: 0, stream: clientB, serverCaps: CapabilitySet(bits: []),
                                  memoryBudget: budget)

        try await serverA.send(SpiceMessage(type: 999, payload: [UInt8](repeating: 1, count: 600)).encode())
        _ = try await a.nextMessage()
        #expect(budget.currentUsage == 600)
        #expect(budget.peakUsage == 600)

        // The second channel cannot fit while `a` holds its message.
        try await serverB.send(SpiceMessage(type: 999, payload: [UInt8](repeating: 2, count: 600)).encode())
        await #expect(throws: ChannelError.memoryBudgetExceeded) { try await b.nextMessage() }
        #expect(budget.currentUsage == 600)  // nothing was reserved by the rejected message

        // Handling the first message returns its reservation, so a new message fits.
        await a.messageHandled()
        #expect(budget.currentUsage == 0)

        try await serverA.send(SpiceMessage(type: 999, payload: [UInt8](repeating: 3, count: 900)).encode())
        let next = try await a.nextMessage()
        #expect(next.payload.count == 900)
        #expect(budget.peakUsage == 900)

        await a.close()
        #expect(budget.currentUsage == 0)
    }

    @Test func budgetIsCheckedBeforeThePayloadIsRead() async throws {
        // The server sends the header only: a pass proves the reservation happens before
        // the client starts reading (and allocating) the body.
        let budget = ChannelMemoryBudget(capacity: 500)
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .main, id: 0, stream: client, serverCaps: CapabilitySet(bits: []),
                                           memoryBudget: budget)
        try await server.send(MiniHeader(type: 999, size: 600).encode())
        await #expect(throws: ChannelError.memoryBudgetExceeded) { try await connection.nextMessage() }
        #expect(budget.currentUsage == 0)
    }

    @Test func closeReleasesADeliveredButUnhandledMessage() async throws {
        let budget = ChannelMemoryBudget(capacity: 4096)
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .main, id: 0, stream: client, serverCaps: CapabilitySet(bits: []),
                                           memoryBudget: budget)
        try await server.send(SpiceMessage(type: 999, payload: [UInt8](repeating: 7, count: 2048)).encode())
        _ = try await connection.nextMessage()
        #expect(budget.currentUsage == 2048)
        await connection.close()
        #expect(budget.currentUsage == 0)
    }

    @Test func baseMessagesReturnTheirReservation() async throws {
        // PING is handled inside `nextMessage`, so its payload must not stay reserved.
        let budget = ChannelMemoryBudget(capacity: 1024)
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .main, id: 0, stream: client, serverCaps: CapabilitySet(bits: []),
                                           memoryBudget: budget)
        var ping = ByteWriter()
        ping.writeU32(1)
        ping.writeU64(0)
        try await server.send(SpiceMessage(type: BaseServerMessage.ping.rawValue, payload: ping.bytes).encode())
        // `nextMessage` handles the ping and blocks on the next header.
        let receive = Task { try await connection.nextMessage() }
        // Wait until the ping was processed and its bytes released.
        var spins = 0
        while budget.currentUsage != 0 && spins < 1000 {
            await Task.yield()
            spins += 1
        }
        #expect(budget.currentUsage == 0)
        receive.cancel()
        await connection.close()
    }
}
