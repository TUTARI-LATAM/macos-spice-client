import Foundation
import Testing
@testable import VNC

@Suite("VNCSession lifecycle and input")
struct VNCSessionLifecycleTests {
    private func connect() async throws -> (session: VNCSession, events: VNCEvents, stream: VNCInMemoryByteStream) {
        let started = try await startSession(TestServer.handshake38None())
        guard case .connected = try await requireEvent(started.events) else {
            throw TestTimeout()
        }
        _ = await started.stream.drainWritten()
        return started
    }

    @Test("close emits disconnected(nil) and ends the event sequence")
    func closeFinishesEvents() async throws {
        let (session, events, _) = try await connect()
        await session.close()
        if case .disconnected(nil)? = try await nextEvent(events) {
            // expected
        } else {
            Issue.record("expected disconnected(nil)")
        }
        #expect(try await nextEvent(events) == nil)
        await session.close() // idempotent
    }

    @Test("server EOF is reported as a disconnect")
    func serverEOF() async throws {
        let (session, events, stream) = try await connect()
        await stream.finishInput()
        guard case let .disconnected(error) = try await requireEvent(events) else {
            Issue.record("expected disconnected")
            await session.close()
            return
        }
        #expect(error == .connectionClosed)
        await session.close()
    }

    @Test("start cannot be called twice; a closed session cannot restart")
    func startStateMachine() async throws {
        let stream = VNCInMemoryByteStream(input: TestServer.handshake38None())
        let session = VNCSession(stream: stream)
        _ = try await session.start()
        do {
            _ = try await session.start()
            Issue.record("expected alreadyStarted")
        } catch let error as VNCError {
            #expect(error == .alreadyStarted)
        }
        await session.close()
        do {
            _ = try await session.start()
            Issue.record("expected sessionClosed")
        } catch let error as VNCError {
            #expect(error == .sessionClosed)
        }
    }

    @Test("a close before start makes start fail with sessionClosed")
    func closeBeforeStart() async throws {
        let stream = VNCInMemoryByteStream(input: TestServer.handshake38None())
        let session = VNCSession(stream: stream)
        await session.close()
        do {
            _ = try await session.start()
            Issue.record("expected sessionClosed")
        } catch let error as VNCError {
            #expect(error == .sessionClosed)
        }
    }

    @Test("input before the handshake completes fails with notStarted")
    func inputBeforeStart() async throws {
        let stream = VNCInMemoryByteStream()
        let session = VNCSession(stream: stream)
        do {
            try await session.sendKeyEvent(keysym: 0x63, down: true)
            Issue.record("expected notStarted")
        } catch let error as VNCError {
            #expect(error == .notStarted)
        }
        await session.close()
    }

    @Test("a failed write terminates the session and is reported")
    func writeFailure() async throws {
        let (session, events, stream) = try await connect()
        await stream.injectWriteError(.closed)
        do {
            try await session.sendKeyEvent(keysym: 0x63, down: true)
            Issue.record("expected write failure")
        } catch let error as VNCError {
            #expect(error == .connectionClosed)
        }
        guard case let .disconnected(error) = try await requireEvent(events) else {
            Issue.record("expected disconnected")
            await session.close()
            return
        }
        #expect(error == .connectionClosed)
        await session.close()
    }

    @Test("pointer coordinates are clamped to the framebuffer")
    func pointerClamping() async throws {
        let (session, _, stream) = try await connect()
        try await session.sendPointerEvent(x: -4, y: 99, buttonMask: 2)
        let chunks = await stream.writtenChunks()
        #expect(chunks == [RFBMessages.pointerEvent(x: 0, y: 2, buttonMask: 2)])
        await session.close()
    }

    @Test("key events are sent with X11 keysyms; unmappable keys are ignored")
    func keyEvents() async throws {
        let (session, _, stream) = try await connect()
        try await session.sendKeyEvent(keysym: 0x63, down: true)
        try await session.sendKeyEvent(forMacKeyCode: 0x24, characters: "\r", down: false)
        try await session.sendKeyEvent(forMacKeyCode: 0x3F, characters: nil, down: true) // Fn: unmappable
        let chunks = await stream.writtenChunks()
        #expect(chunks == [
            RFBMessages.keyEvent(keysym: 0x63, down: true),
            RFBMessages.keyEvent(keysym: 0xFF0D, down: false),
        ])
        await session.close()
    }

    @Test("explicit update requests are cropped to the framebuffer")
    func requestCropping() async throws {
        let (session, events, stream) = try await connect()
        try await session.requestFramebufferUpdate(
            incremental: true,
            rect: VNCRect(x: 2, y: 2, width: 10, height: 10)
        )
        let chunks = await stream.writtenChunks()
        #expect(chunks == [RFBMessages.framebufferUpdateRequest(incremental: true, x: 2, y: 2, width: 2, height: 1)])
        await session.close()
    }

    @Test("session info and surface are readable after the handshake")
    func accessors() async throws {
        let (session, events, _) = try await connect()
        let maybeInfo = await session.sessionInfo
        let info = try #require(maybeInfo)
        #expect(info.width == 4)
        #expect(info.height == 3)
        #expect(info.protocolVersion == .v3_8)
        let maybeSurface = await session.surface
        let surface = try #require(maybeSurface)
        #expect(surface.width == 4)
        #expect(surface.height == 3)
        let current = await session.surface
        #expect(current.map { $0 === surface } == true)
        await session.close()
        #expect(await session.surface != nil) // last surface remains readable after close
    }

    @Test("framebuffer reads are safe while the session keeps updating it")
    func concurrentFramebufferReads() async throws {
        let (session, events, stream) = try await connect()
        let surface = try #require(await session.surface)

        // Feed a sequence of updates and read the surface concurrently. The lock in
        // VNCFramebuffer must make this safe (and the test would crash under TSan if
        // it were not).
        let reader = Task {
            var reads = 0
            for _ in 0..<200 {
                _ = surface.withUnsafeBytes { buffer in buffer.count }
                reads += 1
                await Task.yield()
            }
            return reads
        }
        for iteration in 0..<20 {
            let pixels = Data(repeating: UInt8(iteration), count: 48)
            await stream.feed(TestServer.framebufferUpdate([
                TestServer.rawRect(x: 0, y: 0, width: 4, height: 3, pixels: pixels),
            ]))
            _ = try await requireEvent(events)
        }
        #expect(await reader.value == 200)
        await session.close()
    }
}
