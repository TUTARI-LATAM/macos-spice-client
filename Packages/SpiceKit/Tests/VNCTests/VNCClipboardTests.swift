import Foundation
import Testing
@testable import VNC

@Suite("Bidirectional clipboard")
struct VNCClipboardTests {
    private func startClipboardSession(
        configuration: VNCConfiguration = VNCConfiguration()
    ) async throws -> (session: VNCSession, events: VNCEvents, stream: VNCInMemoryByteStream) {
        let started = try await startSession(TestServer.handshake38None(), configuration: configuration)
        guard case .connected = try await requireEvent(started.events) else {
            throw TestTimeout()
        }
        _ = await started.stream.drainWritten()
        return started
    }

    private func extend(_ payload: Data) -> Data {
        TestServer.serverCutTextExtended(payload)
    }

    @Test("server caps are answered and notify triggers a request")
    func capsAndNotify() async throws {
        let (session, events, stream) = try await startClipboardSession()

        await stream.feed(extend(VNCExtendedClipboardCodec.encodeCaps(textMaxBytes: 1_048_576)))
        var chunks = try await waitForWritten(stream, atLeast: 1)
        var payloads = TestClientMessages.extendedClipboardPayloads(chunks)
        #expect(payloads.count == 1)
        if let payload = payloads.first {
            #expect(try VNCExtendedClipboardCodec.decode(
                payload,
                maxTextBytes: 1_048_576,
                maxInflatedBytes: 2_097_152
            ) == .caps(formatSizes: [.text: 1_048_576]))
        }

        await stream.feed(extend(VNCExtendedClipboardCodec.encodeNotify(.text)))
        chunks = try await waitForWritten(stream, atLeast: 2)
        payloads = TestClientMessages.extendedClipboardPayloads(chunks)
        #expect(payloads.count == 2)
        if payloads.count == 2 {
            #expect(try VNCExtendedClipboardCodec.decode(
                payloads[1],
                maxTextBytes: 1_048_576,
                maxInflatedBytes: 2_097_152
            ) == .request(.text))
        }
        await session.close()
    }

    @Test("guest → Mac: provide delivers UTF-8 text with normalized line endings")
    func receiveProvide() async throws {
        let (session, events, stream) = try await startClipboardSession()
        await stream.feed(extend(VNCExtendedClipboardCodec.encodeCaps(textMaxBytes: 1_048_576)))
        _ = try await waitForWritten(stream, atLeast: 1)

        let payload = try VNCExtendedClipboardCodec.encodeProvide(
            text: "Hola, ¿qué tal? ñandú\r\nsegunda línea",
            maxBytes: 1_048_576
        )
        await stream.feed(extend(payload))

        let event = try await requireEvent(events)
        guard case let .clipboardText(text) = event else {
            Issue.record("expected .clipboardText, got \(event)")
            await session.close()
            return
        }
        #expect(text == "Hola, ¿qué tal? ñandú\nsegunda línea")
        await session.close()
    }

    @Test("Mac → guest: extended provide carries UTF-8 text in zlib")
    func sendProvide() async throws {
        let (session, events, stream) = try await startClipboardSession()
        await stream.feed(extend(VNCExtendedClipboardCodec.encodeCaps(textMaxBytes: 1_048_576)))
        _ = try await waitForWritten(stream, atLeast: 1)
        _ = await stream.drainWritten()

        try await session.setClipboardText("Hola, ¿qué tal? ñandú")
        let chunks = await stream.writtenChunks()
        let payloads = TestClientMessages.extendedClipboardPayloads(chunks)
        #expect(payloads.count == 1)
        if let payload = payloads.first {
            #expect(try VNCExtendedClipboardCodec.decode(
                payload,
                maxTextBytes: 1_048_576,
                maxInflatedBytes: 2_097_152
            ) == .provide(text: "Hola, ¿qué tal? ñandú"))
        }
        await session.close()
    }

    @Test("a server that advertises a zero text size gets notify then provide on request")
    func notifyThenRequestFlow() async throws {
        let (session, events, stream) = try await startClipboardSession()
        await stream.feed(extend(VNCExtendedClipboardCodec.encodeCaps(textMaxBytes: 0)))
        _ = try await waitForWritten(stream, atLeast: 1)
        _ = await stream.drainWritten()

        try await session.setClipboardText("Hola")
        var chunks = try await waitForWritten(stream, atLeast: 1)
        var payloads = TestClientMessages.extendedClipboardPayloads(chunks)
        #expect(payloads.count == 1)
        if let payload = payloads.first {
            #expect(try VNCExtendedClipboardCodec.decode(
                payload,
                maxTextBytes: 1_048_576,
                maxInflatedBytes: 2_097_152
            ) == .notify(.text))
        }

        await stream.feed(extend(VNCExtendedClipboardCodec.encodeRequest(.text)))
        chunks = try await waitForWritten(stream, atLeast: 2)
        payloads = TestClientMessages.extendedClipboardPayloads(chunks)
        #expect(payloads.count == 2)
        if payloads.count == 2 {
            #expect(try VNCExtendedClipboardCodec.decode(
                payloads[1],
                maxTextBytes: 1_048_576,
                maxInflatedBytes: 2_097_152
            ) == .provide(text: "Hola"))
        }
        await session.close()
    }

    @Test("a server request for text is answered with the current local clipboard")
    func answerRequest() async throws {
        let (session, events, stream) = try await startClipboardSession()
        await stream.feed(extend(VNCExtendedClipboardCodec.encodeCaps(textMaxBytes: 1_048_576)))
        _ = try await waitForWritten(stream, atLeast: 1)
        try await session.setClipboardText("datos")
        _ = await stream.drainWritten()

        await stream.feed(extend(VNCExtendedClipboardCodec.encodeRequest(.text)))
        let chunks = try await waitForWritten(stream, atLeast: 1)
        let payloads = TestClientMessages.extendedClipboardPayloads(chunks)
        #expect(payloads.count == 1)
        if let payload = payloads.first {
            #expect(try VNCExtendedClipboardCodec.decode(
                payload,
                maxTextBytes: 1_048_576,
                maxInflatedBytes: 2_097_152
            ) == .provide(text: "datos"))
        }
        await session.close()
    }

    @Test("echoes are deduplicated in both directions")
    func echoDeduplication() async throws {
        let (session, events, stream) = try await startClipboardSession()
        await stream.feed(extend(VNCExtendedClipboardCodec.encodeCaps(textMaxBytes: 1_048_576)))
        _ = try await waitForWritten(stream, atLeast: 1)
        _ = await stream.drainWritten()

        let echoPayload = try VNCExtendedClipboardCodec.encodeProvide(text: "mismo texto", maxBytes: 1_048_576)
        await stream.feed(extend(echoPayload))
        let first = try await requireEvent(events)
        guard case .clipboardText("mismo texto") = first else {
            Issue.record("expected first clipboard event, got \(first)")
            await session.close()
            return
        }

        // The guest echoes the same text again: no second event.
        await stream.feed(extend(echoPayload))
        await stream.feed(TestServer.bell())
        let next = try await requireEvent(events)
        guard case .bell = next else {
            Issue.record("expected .bell after deduplicated clipboard, got \(next)")
            await session.close()
            return
        }

        // The UI writes the same guest text back to the pasteboard: do not send it.
        _ = await stream.drainWritten()
        try await session.setClipboardText("mismo texto")
        #expect(await stream.writtenChunks().isEmpty)
        await session.close()
    }

    @Test("legacy ServerCutText (ISO 8859-1) is delivered")
    func legacyReceive() async throws {
        let (session, events, stream) = try await startClipboardSession()
        let latin1 = Data("Hola, señor".unicodeScalars.map { UInt8($0.value) })
        var message = RFBByteWriter()
        message.writeU8(3)
        message.writeZeros(3)
        message.writeU32(UInt32(latin1.count))
        message.writeData(latin1)
        await stream.feed(message.data)

        let event = try await requireEvent(events)
        guard case let .clipboardText(text) = event else {
            Issue.record("expected .clipboardText, got \(event)")
            await session.close()
            return
        }
        #expect(text == "Hola, señor")
        await session.close()
    }

    @Test("legacy ClientCutText is used before the extended extension is advertised")
    func legacySendFallback() async throws {
        let (session, events, stream) = try await startClipboardSession()
        try await session.setClipboardText("Hola")
        let chunks = await stream.writtenChunks()
        #expect(TestClientMessages.legacyClipboardTexts(chunks) == ["Hola"])

        // Non-Latin-1 text cannot be represented in the legacy format: keep it local.
        _ = await stream.drainWritten()
        try await session.setClipboardText("emoji 😀")
        #expect(await stream.writtenChunks().isEmpty)
        await session.close()
    }

    @Test("oversized legacy ServerCutText is skipped without losing protocol sync")
    func oversizedLegacyReceive() async throws {
        let configuration = VNCConfiguration(maxClipboardTextBytes: 8)
        let (session, events, stream) = try await startClipboardSession(configuration: configuration)
        var message = RFBByteWriter()
        message.writeU8(3)
        message.writeZeros(3)
        message.writeU32(20)
        message.writeData(Data(repeating: 0x41, count: 20))
        await stream.feed(message.data)
        await stream.feed(TestServer.bell())

        let event = try await requireEvent(events)
        guard case .bell = event else {
            Issue.record("expected .bell after skipped oversized clipboard, got \(event)")
            await session.close()
            return
        }
        await session.close()
    }

    @Test("malformed extended clipboard payloads are ignored")
    func malformedExtendedFrame() async throws {
        let (session, events, stream) = try await startClipboardSession()
        var payload = RFBByteWriter()
        payload.writeU32(VNCExtendedClipboardFlags.provide.rawValue) // no format bit
        payload.writeData(Data([0xDE, 0xAD]))
        await stream.feed(extend(payload.data))
        await stream.feed(TestServer.bell())

        let event = try await requireEvent(events)
        guard case .bell = event else {
            Issue.record("expected .bell after malformed clipboard, got \(event)")
            await session.close()
            return
        }
        await session.close()
    }

    @Test("clipboard text above the configured limit is rejected on send")
    func oversizedSend() async throws {
        let configuration = VNCConfiguration(maxClipboardTextBytes: 8)
        let (session, events, stream) = try await startClipboardSession(configuration: configuration)
        do {
            try await session.setClipboardText("123456789")
            Issue.record("expected clipboardTooLarge")
        } catch let error as VNCError {
            #expect(error == .clipboardTooLarge(bytes: 10))
        }
        #expect(await stream.writtenChunks().isEmpty)
        await session.close()
    }

    @Test("clipboard can be disabled")
    func disabledClipboard() async throws {
        let configuration = VNCConfiguration(clipboardEnabled: false)
        let (session, events, stream) = try await startClipboardSession(configuration: configuration)
        let payload = try VNCExtendedClipboardCodec.encodeProvide(text: "ignored", maxBytes: 1_048_576)
        await stream.feed(extend(payload))
        await stream.feed(TestServer.bell())

        let event = try await requireEvent(events)
        guard case .bell = event else {
            Issue.record("expected .bell with clipboard disabled, got \(event)")
            await session.close()
            return
        }
        try await session.setClipboardText("no enviar")
        #expect(await stream.writtenChunks().isEmpty)
        await session.close()
    }
}
