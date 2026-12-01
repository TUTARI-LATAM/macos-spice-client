import Foundation
import Testing
@testable import VNC

@Suite("VNCByteStream")
struct VNCByteStreamTests {
    @Test("readExactly spans arbitrary input chunks")
    func splitChunks() async throws {
        let stream = VNCInMemoryByteStream(chunks: [Data([1, 2]), Data([3]), Data([4, 5])])
        #expect(try await stream.readExactly(3) == Data([1, 2, 3]))
        #expect(try await stream.readExactly(2) == Data([4, 5]))
    }

    @Test("readExactly waits for bytes that arrive later")
    func waitingRead() async throws {
        let stream = VNCInMemoryByteStream()
        let reading = Task { try await stream.readExactly(2) }
        try await Task.sleep(nanoseconds: 10_000_000)
        await stream.feed(Data([0xAA]))
        await stream.feed(Data([0xBB]))
        let result = try await withTimeout { try await reading.value }
        #expect(result == Data([0xAA, 0xBB]))
    }

    @Test("end of input reports endOfStream")
    func endOfStream() async throws {
        let stream = VNCInMemoryByteStream(input: Data([1]))
        await stream.finishInput()
        #expect(try await stream.readExactly(1) == Data([1]))
        do {
            _ = try await stream.readExactly(1)
            Issue.record("expected endOfStream")
        } catch let error as VNCStreamError {
            #expect(error == .endOfStream)
        }
    }

    @Test("close unblocks a pending read with closed")
    func closeUnblocksRead() async throws {
        let stream = VNCInMemoryByteStream()
        let reading = Task { try await stream.readExactly(4) }
        try await Task.sleep(nanoseconds: 10_000_000)
        await stream.close()
        do {
            _ = try await withTimeout { try await reading.value }
            Issue.record("expected closed")
        } catch let error as VNCStreamError {
            #expect(error == .closed)
        }
        #expect(await stream.isClosed)
    }

    @Test("writes are recorded in order and failures are injectable")
    func writes() async throws {
        let stream = VNCInMemoryByteStream()
        try await stream.write(Data([1]))
        try await stream.write(Data([2, 3]))
        #expect(await stream.writtenChunks() == [Data([1]), Data([2, 3])])
        #expect(await stream.drainWritten() == Data([1, 2, 3]))
        #expect(await stream.writtenChunks().isEmpty)

        await stream.injectWriteError(.closed)
        do {
            try await stream.write(Data([4]))
            Issue.record("expected write failure")
        } catch let error as VNCStreamError {
            #expect(error == .closed)
        }
        await stream.close()
        do {
            try await stream.write(Data([5]))
            Issue.record("expected closed")
        } catch let error as VNCStreamError {
            #expect(error == .closed)
        }
    }

    @Test("zero and negative read counts")
    func readCounts() async throws {
        let stream = VNCInMemoryByteStream(input: Data([1]))
        #expect(try await stream.readExactly(0) == Data())
        do {
            _ = try await stream.readExactly(-1)
            Issue.record("expected invalidCount")
        } catch let error as VNCStreamError {
            #expect(error == .invalidCount(-1))
        }
    }

    @Test("feeding after the input is finished is ignored")
    func feedAfterFinish() async throws {
        let stream = VNCInMemoryByteStream()
        await stream.finishInput()
        await stream.feed(Data([1]))
        do {
            _ = try await stream.readExactly(1)
            Issue.record("expected endOfStream")
        } catch let error as VNCStreamError {
            #expect(error == .endOfStream)
        }
    }

    @Test("readExactly is cancellable")
    func cancellation() async throws {
        let stream = VNCInMemoryByteStream()
        let reading = Task { () -> VNCStreamError? in
            do {
                _ = try await stream.readExactly(1)
                return nil
            } catch let error as VNCStreamError {
                return error
            } catch {
                return nil
            }
        }
        try await Task.sleep(nanoseconds: 10_000_000)
        reading.cancel()
        let error = try await withTimeout { await reading.value }
        #expect(error == .cancelled)
    }
}

@Suite("VNCEventChannel")
struct VNCEventChannelTests {
    @Test("events are delivered in order")
    func ordering() async throws {
        let channel = VNCEventChannel(capacity: 4)
        await channel.send(.bell)
        await channel.send(.bell)
        await channel.finish(with: .disconnected(nil))
        let events = VNCEvents(channel: channel)
        #expect(try await nextEvent(events) != nil)
        #expect(try await nextEvent(events) != nil)
        if case .disconnected(nil)? = try await nextEvent(events) {
            // expected
        } else {
            Issue.record("expected final disconnected event")
        }
        #expect(try await nextEvent(events) == nil)
    }

    @Test("the producer suspends when the bounded queue is full")
    func backpressure() async throws {
        let channel = VNCEventChannel(capacity: 1)
        await channel.send(.bell)

        let producer = Task {
            await channel.send(.bell)
            return true
        }
        // Give the producer a chance to run; it must still be blocked.
        try await Task.sleep(nanoseconds: 30_000_000)
        do {
            _ = try await withTimeout(0.05) { await producer.value }
            Issue.record("producer should be blocked while the queue is full")
        } catch is TestTimeout {
            // expected
        }

        let events = VNCEvents(channel: channel)
        #expect(try await nextEvent(events) != nil)
        #expect(try await withTimeout { await producer.value })
        #expect(try await nextEvent(events) != nil)
        await channel.finish(with: nil)
        #expect(try await nextEvent(events) == nil)
    }

    @Test("finish wakes a blocked producer and the final event is still delivered")
    func finishWakesProducer() async throws {
        let channel = VNCEventChannel(capacity: 1)
        await channel.send(.bell)
        let producer = Task { await channel.send(.bell) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await channel.finish(with: .disconnected(nil))

        let events = VNCEvents(channel: channel)
        #expect(try await nextEvent(events) != nil)
        if case .disconnected(nil)? = try await nextEvent(events) {
            // expected
        } else {
            Issue.record("expected final disconnected event")
        }
        #expect(try await nextEvent(events) == nil)
        _ = try await withTimeout { await producer.value }
    }
}
