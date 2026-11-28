import Testing
@testable import SpiceChannels
import SpiceTransport
import SpiceWire

/// Regression tests for CORE-08: the cursor cache is bounded by bytes as well as by entry
/// count, so a server sending distinct `CACHE_ME` shapes cannot retain hundreds of MiB.
@Suite("Cursor cache limits")
struct CursorChannelTests {
    /// One `SPICE_MSG_CURSOR_SET` carrying an alpha cursor. `fromCache` omits shape data.
    private func cursorSet(unique: UInt64, flags: CursorFlags, size: UInt16) -> SpiceMessage {
        var writer = ByteWriter()
        writer.writeI16(0)
        writer.writeI16(0)
        writer.writeU8(1)  // visible
        writer.writeU16(flags.rawValue)
        if !flags.contains(.none) {
            writer.writeU64(unique)
            writer.writeU8(CursorType.alpha.rawValue)
            writer.writeU16(size)
            writer.writeU16(size)
            writer.writeU16(0)
            writer.writeU16(0)
            if !flags.contains(.fromCache) {
                writer.writeBytes([UInt8](repeating: 0xFF, count: Int(size) * Int(size) * 4))
            }
        }
        return SpiceMessage(type: CursorServerMessage.set.rawValue, payload: writer.bytes)
    }

    /// Consumes events until the next `.shape`; returns its image (`nil` for a cache miss).
    private func nextShape(_ iterator: inout AsyncStream<CursorEvent>.AsyncIterator) async -> CursorImage? {
        while let event = await iterator.next() {
            if case .shape(let image) = event { return image }
        }
        return nil
    }

    @Test func byteBudgetEvictsAndFromCacheMissesAfterEviction() async throws {
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .cursor, id: 0, stream: client, serverCaps: CapabilitySet(bits: []))
        let (events, sink) = AsyncStream<CursorEvent>.makeStream()
        // 8×8 alpha cursor = 256 B, so the 512 B budget holds exactly two.
        let channel = CursorChannel(connection: connection, events: sink, cacheByteBudget: 512)
        let loop = Task { try await channel.run() }
        var iterator = events.makeAsyncIterator()

        for unique in 1...2 {
            try await server.send(cursorSet(unique: UInt64(unique), flags: [.cacheMe], size: 8).encode())
            #expect(await nextShape(&iterator) != nil)
        }
        #expect(await channel.cacheEntryCount == 2)
        #expect(await channel.cachedByteCount == 512)

        // A third distinct shape would exceed the byte budget: evict instead of growing.
        try await server.send(cursorSet(unique: 3, flags: [.cacheMe], size: 8).encode())
        #expect(await nextShape(&iterator) != nil)
        #expect(await channel.cacheEntryCount == 1)
        #expect(await channel.cachedByteCount == 256)

        // Evicted ids are misses; the newest entry is still served from the cache.
        try await server.send(cursorSet(unique: 1, flags: [.fromCache], size: 8).encode())
        #expect(await nextShape(&iterator) == nil)
        try await server.send(cursorSet(unique: 3, flags: [.fromCache], size: 8).encode())
        #expect(await nextShape(&iterator) != nil)

        // INVAL_ALL releases the retained bytes.
        try await server.send(SpiceMessage(type: CursorServerMessage.invalAll.rawValue, payload: []).encode())
        try await server.send(cursorSet(unique: 4, flags: [.cacheMe], size: 8).encode())
        #expect(await nextShape(&iterator) != nil)
        #expect(await channel.cachedByteCount == 256)

        loop.cancel()
        await channel.close()
    }

    @Test func entryCountCapStillEvicts() async throws {
        let (client, server) = await MemoryByteStream.pair()
        let connection = ChannelConnection(type: .cursor, id: 0, stream: client, serverCaps: CapabilitySet(bits: []))
        let (events, sink) = AsyncStream<CursorEvent>.makeStream()
        let channel = CursorChannel(connection: connection, events: sink)  // default 16 MiB byte budget
        let loop = Task { try await channel.run() }
        var iterator = events.makeAsyncIterator()

        // 1×1 cursors are 4 B, so only the entry count can trip.
        let count = CursorChannel.maxCacheEntries + 1
        for unique in 1...count {
            try await server.send(cursorSet(unique: UInt64(unique), flags: [.cacheMe], size: 1).encode())
            #expect(await nextShape(&iterator) != nil)
        }
        #expect(await channel.cacheEntryCount == 1)
        #expect(await channel.cachedByteCount == 4)

        loop.cancel()
        await channel.close()
    }
}
