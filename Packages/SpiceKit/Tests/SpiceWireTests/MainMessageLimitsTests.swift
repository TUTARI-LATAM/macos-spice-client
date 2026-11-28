import Testing
import SpiceWire

/// Regression test for CORE-12: the server-controlled `ChannelsList` count is capped
/// before anything is allocated or iterated.
@Suite("Main message limits")
struct MainMessageLimitsTests {
    @Test func channelsListCountIsBoundedBeforeAllocation() throws {
        // Declared-but-absent entries: the count cap must fire before the truncation check.
        var declared = ByteWriter()
        declared.writeU32(UInt32(ChannelsList.maxChannels + 1))
        #expect(throws: WireError.limitExceeded("channels list \(ChannelsList.maxChannels + 1)")) {
            try ChannelsList(decoding: declared.bytes)
        }

        // The old failure mode: a 128 MiB header declaring ~64 M entries.
        var huge = ByteWriter()
        huge.writeU32(64_000_000)
        #expect(throws: WireError.self) { try ChannelsList(decoding: huge.bytes) }

        // The maximum legal list still parses, so the protocol keeps working.
        var maximum = ByteWriter()
        maximum.writeU32(UInt32(ChannelsList.maxChannels))
        for index in 0..<ChannelsList.maxChannels {
            maximum.writeU8(UInt8(index % 250))
            maximum.writeU8(0)
        }
        let list = try ChannelsList(decoding: maximum.bytes)
        #expect(list.channels.count == ChannelsList.maxChannels)
        #expect(list.channels.first == ChannelsList.Entry(rawType: 0, id: 0))
    }
}
