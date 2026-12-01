import Foundation
import Testing
@testable import VNC

@Suite("Framebuffer updates")
struct VNCFrameTests {
    private func startFrameSession(
        width: Int = 4,
        height: Int = 3
    ) async throws -> (session: VNCSession, events: VNCEvents, stream: VNCInMemoryByteStream) {
        let serverBytes = TestServer.handshake38None(width: width, height: height)
        let started = try await startSession(serverBytes)
        guard case .connected = try await requireEvent(started.events) else {
            throw TestTimeout()
        }
        return started
    }

    private func requireFrame(_ events: VNCEvents, timeoutSeconds: Double = 2) async throws -> VNCFrameUpdate {
        let event = try await requireEvent(events, timeoutSeconds: timeoutSeconds)
        guard case let .frame(update) = event else {
            Issue.record("expected .frame, got \(event)")
            throw TestTimeout()
        }
        return update
    }

    @Test("Raw update applies BGRA pixels, reports dirty rects and requests the next frame")
    func rawUpdate() async throws {
        let (session, events, stream) = try await startFrameSession()
        _ = await stream.drainWritten()

        let pixels = Data([
            10, 20, 30, 0,
            40, 50, 60, 0,
            70, 80, 90, 0,
            100, 110, 120, 0,
        ])
        await stream.feed(TestServer.framebufferUpdate([
            TestServer.rawRect(x: 1, y: 1, width: 2, height: 2, pixels: pixels),
        ]))

        let update = try await requireFrame(events)
        #expect(update.dirtyRects == [VNCRect(x: 1, y: 1, width: 2, height: 2)])
        #expect(!update.isResize)
        #expect(update.sequence == 1)
        #expect(update.framebuffer.width == 4)
        #expect(update.framebuffer.height == 3)
        #expect(update.framebuffer.pixelValue(atX: 1, y: 1) == 0x001E_140A) // B10 G20 R30
        #expect(update.framebuffer.pixelValue(atX: 2, y: 2) == 0x0078_6E64) // B100 G110 R120
        #expect(update.framebuffer.pixelValue(atX: 0, y: 0) == 0)

        let chunks = try await waitForWritten(stream, atLeast: 1)
        #expect(chunks.last == RFBMessages.framebufferUpdateRequest(incremental: true, x: 0, y: 0, width: 4, height: 3))
        await session.close()
    }

    @Test("CopyRect copies pixels and reports both rectangles dirty")
    func copyRectUpdate() async throws {
        let (session, events, stream) = try await startFrameSession()
        _ = await stream.drainWritten()

        var pixels = Data()
        for value in 1...12 {
            pixels.append(contentsOf: [UInt8(value), 0, 0, 0])
        }
        await stream.feed(TestServer.framebufferUpdate([
            TestServer.rawRect(x: 0, y: 0, width: 4, height: 3, pixels: pixels),
            TestServer.copyRect(x: 2, y: 1, width: 2, height: 2, sourceX: 0, sourceY: 0),
        ]))

        let update = try await requireFrame(events)
        #expect(update.dirtyRects == [
            VNCRect(x: 0, y: 0, width: 4, height: 3),
            VNCRect(x: 2, y: 1, width: 2, height: 2),
        ])
        #expect(update.framebuffer.pixelValue(atX: 2, y: 1) == 0x0000_0001)
        #expect(update.framebuffer.pixelValue(atX: 3, y: 2) == 0x0000_0006)
        await session.close()
    }

    @Test("DesktopSize resizes the framebuffer and requests a non-incremental update")
    func desktopSize() async throws {
        let (session, events, stream) = try await startFrameSession()
        _ = await stream.drainWritten()

        await stream.feed(TestServer.framebufferUpdate([
            TestServer.pseudoRect(x: 0, y: 0, width: 8, height: 6, encoding: RFBEncoding.desktopSize.wireValue),
        ]))

        let update = try await requireFrame(events)
        #expect(update.isResize)
        #expect(update.framebuffer.width == 8)
        #expect(update.framebuffer.height == 6)
        #expect(update.dirtyRects == [VNCRect(x: 0, y: 0, width: 8, height: 6)])
        let chunks = try await waitForWritten(stream, atLeast: 1)
        #expect(chunks.last == RFBMessages.framebufferUpdateRequest(incremental: false, x: 0, y: 0, width: 8, height: 6))
        #expect(await session.surface?.width == 8)
        await session.close()
    }

    @Test("cursor pseudo-rectangles are skipped safely")
    func cursorPseudoRectangles() async throws {
        let (session, events, stream) = try await startFrameSession()
        _ = await stream.drainWritten()

        // Cursor 2×2: 4 pixels × 4 bytes + 1 bitmask byte per row = 18 bytes.
        let cursorPayload = Data(count: 18)
        // XCursor 2×2: 6 header bytes + 2 bitmaps × 1 byte per row = 10 bytes.
        let xCursorPayload = Data(count: 10)
        await stream.feed(TestServer.framebufferUpdate([
            TestServer.pseudoRect(x: 0, y: 0, width: 2, height: 2, encoding: -239, payload: cursorPayload),
            TestServer.pseudoRect(x: 0, y: 0, width: 2, height: 2, encoding: -240, payload: xCursorPayload),
            TestServer.rawRect(x: 0, y: 0, width: 1, height: 1, pixels: Data([1, 2, 3, 0])),
        ]))

        let update = try await requireFrame(events)
        #expect(update.dirtyRects == [VNCRect(x: 0, y: 0, width: 1, height: 1)])
        #expect(update.framebuffer.pixelValue(atX: 0, y: 0) == 0x0003_0201)
        await session.close()
    }

    @Test("LastRect terminates the rectangle list without a frame")
    func lastRect() async throws {
        let (session, events, stream) = try await startFrameSession()
        _ = await stream.drainWritten()

        await stream.feed(TestServer.framebufferUpdate([
            TestServer.pseudoRect(x: 0, y: 0, width: 0, height: 0, encoding: -224),
        ]))
        await stream.feed(TestServer.bell())

        // No .frame must be emitted for a pseudo-only update; the bell is next.
        let event = try await requireEvent(events)
        guard case .bell = event else {
            Issue.record("expected .bell, got \(event)")
            await session.close()
            return
        }
        _ = try await waitForWritten(stream, atLeast: 1) // next update request still pipelined
        await session.close()
    }

    @Test("bell, colour map, fence, xvp and continuous-update messages are handled")
    func miscellaneousServerMessages() async throws {
        let (session, events, stream) = try await startFrameSession()
        _ = await stream.drainWritten()

        // SetColourMapEntries with zero entries.
        await stream.feed(Data([1, 0, 0, 0, 0, 0]))
        // ServerFence with an empty payload.
        await stream.feed(Data([248, 0, 0, 0, 0, 0, 0, 0, 0]))
        // xvp server message.
        await stream.feed(Data([250, 0, 0, 1]))
        // EndOfContinuousUpdates.
        await stream.feed(Data([150]))
        await stream.feed(TestServer.bell())

        let event = try await requireEvent(events)
        guard case .bell = event else {
            Issue.record("expected .bell, got \(event)")
            await session.close()
            return
        }
        await session.close()
    }

    @Test("a raw rectangle outside the framebuffer disconnects with a protocol error")
    func outOfBoundsRawRectangle() async throws {
        let (session, events, stream) = try await startFrameSession()
        await stream.feed(TestServer.framebufferUpdate([
            TestServer.rawRect(x: 3, y: 0, width: 2, height: 1, pixels: Data(count: 8)),
        ]))

        let event = try await requireEvent(events)
        guard case let .disconnected(error) = event else {
            Issue.record("expected .disconnected, got \(event)")
            await session.close()
            return
        }
        guard case .protocolError = error else {
            Issue.record("expected protocolError, got \(String(describing: error))")
            await session.close()
            return
        }
        await session.close()
    }

    @Test("an unknown encoding disconnects instead of losing protocol sync")
    func unknownEncoding() async throws {
        let (session, events, stream) = try await startFrameSession()
        await stream.feed(TestServer.framebufferUpdate([
            TestServer.rectangleHeader(x: 0, y: 0, width: 1, height: 1, encoding: 7, pixelData: Data()),
        ]))

        let event = try await requireEvent(events)
        guard case let .disconnected(error) = event else {
            Issue.record("expected .disconnected, got \(event)")
            await session.close()
            return
        }
        #expect(error == .unsupportedEncoding(7))
        await session.close()
    }

    @Test("too many rectangles are rejected before reading their headers")
    func tooManyRectangles() async throws {
        let (session, events, stream) = try await startFrameSession()
        var writer = RFBByteWriter()
        writer.writeU8(0) // FramebufferUpdate
        writer.writeU8(0)
        writer.writeU16(4097)
        await stream.feed(writer.data)

        let event = try await requireEvent(events)
        guard case let .disconnected(error) = event else {
            Issue.record("expected .disconnected, got \(event)")
            await session.close()
            return
        }
        guard case .protocolError = error else {
            Issue.record("expected protocolError, got \(String(describing: error))")
            await session.close()
            return
        }
        await session.close()
    }

    @Test("a truncated stream disconnects cleanly with connectionClosed")
    func truncatedStream() async throws {
        let (session, events, stream) = try await startFrameSession()
        await stream.feed(TestServer.framebufferUpdate([
            TestServer.rawRect(x: 0, y: 0, width: 2, height: 2, pixels: Data(count: 10)),
        ]))
        await stream.finishInput()

        let event = try await requireEvent(events)
        guard case let .disconnected(error) = event else {
            Issue.record("expected .disconnected, got \(event)")
            await session.close()
            return
        }
        #expect(error == .connectionClosed)
        await session.close()
    }
}
