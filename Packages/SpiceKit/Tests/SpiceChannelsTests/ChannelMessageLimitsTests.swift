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

    // MARK: - Budget bookkeeping and failure paths

    /// The budget is the session-wide hard limit (SEC-02): its default must stay at the
    /// documented 256 MiB and it must never go negative or grow past its capacity.
    @Test func budgetCapacityDefaultAndArithmeticAreExact() {
        #expect(ChannelMemoryBudget.defaultCapacity == 256 * 1024 * 1024)
        #expect(ChannelConnection.maxMessageSize(for: .display) * 2 == ChannelMemoryBudget.defaultCapacity)

        #expect(ChannelMemoryBudget(capacity: -1).capacity == 0)
        let zero = ChannelMemoryBudget(capacity: 0)
        #expect(zero.tryAcquire(0))
        #expect(zero.tryAcquire(-4))
        #expect(!zero.tryAcquire(1))
        #expect(zero.currentUsage == 0)

        let budget = ChannelMemoryBudget(capacity: 100)
        #expect(budget.tryAcquire(60))
        #expect(budget.tryAcquire(40))
        #expect(budget.currentUsage == 100)
        #expect(budget.peakUsage == 100)
        #expect(!budget.tryAcquire(1))
        #expect(budget.currentUsage == 100)
        budget.release(0)
        budget.release(-1)
        #expect(budget.currentUsage == 100)
        budget.release(60)
        #expect(budget.currentUsage == 40)
        // An over-release must clamp at zero: a negative counter would hand out budget
        // that does not exist and break the bound for later messages.
        budget.release(1_000)
        #expect(budget.currentUsage == 0)
        #expect(budget.peakUsage == 100)
        #expect(budget.tryAcquire(100))
    }

    /// The per-channel cap is checked before the aggregate budget is touched, so an
    /// impossible declaration is reported as `messageTooLarge` and leaves the budget free.
    @Test func oversizeDeclarationIsRejectedBeforeTheBudgetIsTouched() async throws {
        let budget = ChannelMemoryBudget(capacity: 1)
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .main, id: 0, stream: client, serverCaps: CapabilitySet(bits: []),
                                           memoryBudget: budget)
        let oversize = ChannelConnection.maxMessageSize(for: .main) + 1
        try await server.send(MiniHeader(type: 999, size: oversize).encode())
        await #expect(throws: ChannelError.messageTooLarge(oversize)) {
            try await connection.nextMessage()
        }
        #expect(budget.currentUsage == 0)
    }

    /// A declared body that never arrives (server stalls then closes) must give its
    /// reservation back; otherwise a peer could exhaust the budget without sending bytes.
    @Test func bodyReadFailureReturnsTheReservation() async throws {
        let budget = ChannelMemoryBudget(capacity: 1000)
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .main, id: 0, stream: client, serverCaps: CapabilitySet(bits: []),
                                           memoryBudget: budget)
        try await server.send(MiniHeader(type: 999, size: 600).encode())
        try await server.send([UInt8](repeating: 0x41, count: 10))  // only a partial body
        let receive = Task { try await connection.nextMessage() }
        var spins = 0
        while budget.currentUsage != 600 && spins < 1000 {
            await Task.yield()
            spins += 1
        }
        #expect(budget.currentUsage == 600)

        await server.close()
        await #expect(throws: TransportError.closed) { try await receive.value }
        #expect(budget.currentUsage == 0)
    }

    /// A zero-length message is legal on several channels and must not reserve anything.
    @Test func zeroLengthMessagesDoNotReserveBudget() async throws {
        let budget = ChannelMemoryBudget(capacity: 10)
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .main, id: 0, stream: client, serverCaps: CapabilitySet(bits: []),
                                           memoryBudget: budget)
        try await server.send(SpiceMessage(type: 999, payload: []).encode())
        let message = try await connection.nextMessage()
        #expect(message.payload.isEmpty)
        #expect(budget.currentUsage == 0)
        await connection.messageHandled()
        #expect(budget.currentUsage == 0)
        await connection.close()
    }
}
