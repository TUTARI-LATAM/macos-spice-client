import Foundation
import Testing
@testable import VNC

/// Failure thrown when a test waits longer than its deadline.
struct TestTimeout: Error {}

/// Resumes a continuation exactly once, whichever of the operation or the deadline
/// wins. Needed because a timed-out operation may be blocked on work that is not
/// cancellation-aware; waiting for it in a task group would hang the suite.
private final class TimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<T, any Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// Runs `operation` with a deadline so a broken session fails the test instead of
/// hanging the suite.
func withTimeout<T: Sendable>(
    _ seconds: Double = 2,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let race = TimeoutRace(continuation)
        let operationTask = Task {
            do {
                race.resume(.success(try await operation()))
            } catch {
                race.resume(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            operationTask.cancel()
            race.resume(.failure(TestTimeout()))
        }
    }
}

/// Returns the next event, or `nil` when the sequence ended.
func nextEvent(_ events: VNCEvents, timeoutSeconds: Double = 2) async throws -> VNCEvent? {
    try await withTimeout(timeoutSeconds) {
        var iterator = events.makeAsyncIterator()
        return await iterator.next()
    }
}

/// Returns the next event, failing the test on timeout or end of stream.
func requireEvent(_ events: VNCEvents, timeoutSeconds: Double = 2) async throws -> VNCEvent {
    guard let event = try await nextEvent(events, timeoutSeconds: timeoutSeconds) else {
        throw TestTimeout()
    }
    return event
}

/// Waits until the client has written at least `count` messages, then returns them.
func waitForWritten(
    _ stream: VNCInMemoryByteStream,
    atLeast count: Int,
    timeoutSeconds: Double = 2
) async throws -> [Data] {
    try await withTimeout(timeoutSeconds) {
        while true {
            try Task.checkCancellation()
            let chunks = await stream.writtenChunks()
            if chunks.count >= count {
                return chunks
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

/// Starts a session against already-buffered server bytes.
func startSession(
    _ serverBytes: Data,
    configuration: VNCConfiguration = VNCConfiguration()
) async throws -> (session: VNCSession, events: VNCEvents, stream: VNCInMemoryByteStream) {
    let stream = VNCInMemoryByteStream(input: serverBytes)
    let session = VNCSession(configuration: configuration, stream: stream)
    let events = try await session.start()
    return (session, events, stream)
}

/// Helpers that build scripted RFB server traffic byte-for-byte.
enum TestServer {
    static let challenge = Data((0...15).map(UInt8.init))

    static var bgraPixelFormatBytes: Data {
        var writer = RFBByteWriter()
        RFBPixelFormat.bgra32.encode(to: &writer)
        return writer.data
    }

    static func version(_ string: String = "RFB 003.008\n") -> Data {
        Data(string.utf8)
    }

    static func securityList(_ types: [UInt8]) -> Data {
        Data([UInt8(types.count)] + types)
    }

    static func securityResult(_ status: UInt32, reason: String? = nil) -> Data {
        var writer = RFBByteWriter()
        writer.writeU32(status)
        if let reason {
            let bytes = Data(reason.utf8)
            writer.writeU32(UInt32(bytes.count))
            writer.writeData(bytes)
        }
        return writer.data
    }

    static func securityType33(_ type: UInt32) -> Data {
        var writer = RFBByteWriter()
        writer.writeU32(type)
        return writer.data
    }

    static func serverInit(
        width: Int = 4,
        height: Int = 3,
        name: String = "test-vnc",
        pixelFormat: Data? = nil
    ) -> Data {
        var writer = RFBByteWriter()
        writer.writeU16(UInt16(width))
        writer.writeU16(UInt16(height))
        writer.writeData(pixelFormat ?? bgraPixelFormatBytes)
        let nameBytes = Data(name.utf8)
        writer.writeU32(UInt32(nameBytes.count))
        writer.writeData(nameBytes)
        return writer.data
    }

    /// RFB 3.8 with security type None.
    static func handshake38None(width: Int = 4, height: Int = 3) -> Data {
        var data = version()
        data.append(securityList([RFBSecurityType.none.rawValue]))
        data.append(securityResult(0))
        data.append(serverInit(width: width, height: height))
        return data
    }

    /// RFB 3.3 with security type None (no security result, no type selection).
    static func handshake33None(width: Int = 4, height: Int = 3) -> Data {
        var data = version("RFB 003.003\n")
        data.append(securityType33(UInt32(RFBSecurityType.none.rawValue)))
        data.append(serverInit(width: width, height: height))
        return data
    }

    static func framebufferUpdate(_ rectangles: [Data]) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(0) // FramebufferUpdate
        writer.writeU8(0) // padding
        writer.writeU16(UInt16(rectangles.count))
        for rectangle in rectangles {
            writer.writeData(rectangle)
        }
        return writer.data
    }

    static func rawRect(x: Int, y: Int, width: Int, height: Int, pixels: Data) -> Data {
        rectangleHeader(x: x, y: y, width: width, height: height, encoding: 0, pixelData: pixels)
    }

    static func copyRect(x: Int, y: Int, width: Int, height: Int, sourceX: Int, sourceY: Int) -> Data {
        var writer = RFBByteWriter()
        writer.writeU16(UInt16(sourceX))
        writer.writeU16(UInt16(sourceY))
        return rectangleHeader(x: x, y: y, width: width, height: height, encoding: 1, pixelData: writer.data)
    }

    static func pseudoRect(x: Int, y: Int, width: Int, height: Int, encoding: Int32, payload: Data = Data()) -> Data {
        rectangleHeader(x: x, y: y, width: width, height: height, encoding: encoding, pixelData: payload)
    }

    static func rectangleHeader(
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        encoding: Int32,
        pixelData: Data
    ) -> Data {
        var writer = RFBByteWriter()
        writer.writeU16(UInt16(x))
        writer.writeU16(UInt16(y))
        writer.writeU16(UInt16(width))
        writer.writeU16(UInt16(height))
        writer.writeS32(encoding)
        writer.writeData(pixelData)
        return writer.data
    }

    static func serverCutTextLegacy(_ text: String) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(3) // ServerCutText
        writer.writeZeros(3)
        let bytes = Data(text.utf8)
        writer.writeU32(UInt32(bytes.count))
        writer.writeData(bytes)
        return writer.data
    }

    static func serverCutTextExtended(_ payload: Data) -> Data {
        var writer = RFBByteWriter()
        writer.writeU8(3) // ServerCutText
        writer.writeZeros(3)
        writer.writeS32(-Int32(payload.count))
        writer.writeData(payload)
        return writer.data
    }

    static func bell() -> Data {
        Data([2])
    }
}

/// Parses the client's recorded writes into individual RFB messages.
enum TestClientMessages {
    /// Returns extended `ClientCutText` payloads in order (type 6 with negative length).
    static func extendedClipboardPayloads(_ chunks: [Data]) -> [Data] {
        var payloads: [Data] = []
        for chunk in chunks {
            var reader = RFBByteReader(chunk)
            guard let type = try? reader.readU8(), type == RFBClientMessageType.clientCutText.rawValue else {
                continue
            }
            guard (try? reader.skip(3)) != nil,
                  let length = try? reader.readS32(),
                  length < 0 else {
                continue
            }
            let payloadLength = Int(-length)
            if let payload = try? reader.readData(count: payloadLength) {
                payloads.append(payload)
            }
        }
        return payloads
    }

    /// Returns legacy `ClientCutText` texts in order (type 6 with positive length).
    static func legacyClipboardTexts(_ chunks: [Data]) -> [String] {
        var texts: [String] = []
        for chunk in chunks {
            var reader = RFBByteReader(chunk)
            guard let type = try? reader.readU8(), type == RFBClientMessageType.clientCutText.rawValue else {
                continue
            }
            guard (try? reader.skip(3)) != nil,
                  let length = try? reader.readS32(),
                  length >= 0,
                  let data = try? reader.readData(count: Int(length)) else {
                continue
            }
            texts.append(String(data: data, encoding: .isoLatin1) ?? "")
        }
        return texts
    }

    static func pixelValues(_ data: Data) -> [UInt32] {
        stride(from: 0, to: data.count - data.count % 4, by: 4).map { offset in
            UInt32(data[data.startIndex + offset])
                | UInt32(data[data.startIndex + offset + 1]) << 8
                | UInt32(data[data.startIndex + offset + 2]) << 16
                | UInt32(data[data.startIndex + offset + 3]) << 24
        }
    }
}
