import Testing
@testable import SpiceAgent
import SpiceWire

/// Regression tests for CORE-13: AGENT_DATA payloads are rejected against the protocol's
/// 2 KiB limit before the assembler buffers anything, and the assembler's own buffers are
/// bounded as a second line of defence.
@Suite("Agent data limits")
struct AgentDataLimitsTests {
    private func header(declaring size: UInt32) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeU32(vdAgentProtocol)
        writer.writeU32(AgentMessageType.clipboard.rawValue)
        writer.writeU64(0)
        writer.writeU32(size)
        return writer.bytes
    }

    @Test func oversizedChunkIsRejectedBeforeBuffering() throws {
        var assembler = AgentMessageAssembler()
        #expect(throws: WireError.limitExceeded("agent chunk \(vdAgentMaxDataSize + 1)")) {
            try assembler.feed([UInt8](repeating: 0, count: vdAgentMaxDataSize + 1))
        }
        // The rejected bytes were not retained: a legal chunk starts from an empty buffer.
        let valid = AgentMessage(type: .clipboard, data: [0xAA])
        #expect(try assembler.feed(valid.encodeChunks()[0]) == [valid])
    }

    @Test func headerDeclaredSizeIsStillBounded() {
        var assembler = AgentMessageAssembler()
        #expect(throws: WireError.limitExceeded("agent message \(assembler.maxMessageSize + 1)")) {
            try assembler.feed(header(declaring: UInt32(assembler.maxMessageSize + 1)))
        }
    }

    @Test func legalMessagesStillAssembleAcrossChunks() throws {
        let message = AgentMessage(type: .clipboard, data: [UInt8](repeating: 0x5A, count: 5000))
        var assembler = AgentMessageAssembler()
        var assembled: [AgentMessage] = []
        for chunk in message.encodeChunks() {
            #expect(chunk.count <= vdAgentMaxDataSize)
            assembled += try assembler.feed(chunk)
        }
        #expect(assembled == [message])
    }
}
