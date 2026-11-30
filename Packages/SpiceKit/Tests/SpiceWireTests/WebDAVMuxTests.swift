import Testing
import SpiceWire

/// WebDAV mux framing (`int64 client_id` + `uint16 size` + payload).
@Suite("WebDAV mux")
struct WebDAVMuxTests {
    private func join(_ frames: [[UInt8]]) -> [UInt8] {
        frames.reduce(into: []) { $0.append(contentsOf: $1) }
    }

    @Test func frameLayoutIsLittleEndian() throws {
        let bytes = try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 1, data: [0xAA, 0xBB]))
        #expect(bytes.count == 12)
        #expect(bytes[0] == 1)  // client id low byte
        for index in 1 ..< 8 { #expect(bytes[index] == 0) }
        #expect(bytes[8] == 2)  // size low byte
        #expect(bytes[9] == 0)
        #expect(Array(bytes[10...]) == [0xAA, 0xBB])
    }

    @Test func decodeRoundTrip() throws {
        var decoder = WebDAVMuxDecoder()
        let frames = try decoder.feed(try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 42, data: [1, 2, 3])))
        #expect(frames == [WebDAVFrame(clientID: 42, data: [1, 2, 3])])
        #expect(decoder.pendingByteCount == 0)
    }

    @Test func multipleFramesInOneMessage() throws {
        var decoder = WebDAVMuxDecoder()
        var bytes: [UInt8] = []
        bytes += try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 1, data: [0x01]))
        bytes += try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 2, data: [0x02, 0x03]))
        bytes += try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 3))
        let frames = try decoder.feed(bytes)
        #expect(frames == [
            WebDAVFrame(clientID: 1, data: [0x01]),
            WebDAVFrame(clientID: 2, data: [0x02, 0x03]),
            WebDAVFrame(clientID: 3, data: []),
        ])
    }

    @Test func frameSplitAcrossSingleByteFeeds() throws {
        var decoder = WebDAVMuxDecoder()
        let wire = try WebDAVMux.encodeFrame(WebDAVFrame(clientID: -7, data: Array("hello".utf8)))
        var frames: [WebDAVFrame] = []
        for byte in wire {
            frames += try decoder.feed([byte])
        }
        #expect(frames == [WebDAVFrame(clientID: -7, data: Array("hello".utf8))])
        #expect(decoder.pendingByteCount == 0)
    }

    @Test func frameSplitIntoEveryOtherByte() throws {
        var decoder = WebDAVMuxDecoder()
        let wire = try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 9, data: [1, 2, 3, 4, 5, 6, 7]))
        var frames: [WebDAVFrame] = []
        var index = 0
        while index < wire.count {
            let end = min(index + 3, wire.count)
            frames += try decoder.feed(Array(wire[index ..< end]))
            index = end
        }
        #expect(frames == [WebDAVFrame(clientID: 9, data: [1, 2, 3, 4, 5, 6, 7])])
    }

    @Test func zeroLengthFrameIsEOF() throws {
        var decoder = WebDAVMuxDecoder()
        let frames = try decoder.feed(try WebDAVMux.encodeFrame(WebDAVFrame(clientID: -1)))
        #expect(frames.count == 1)
        #expect(frames[0].isEOF)
        #expect(frames[0].clientID == -1)
    }

    @Test func clientIDBoundariesRoundTrip() throws {
        let ids: [Int64] = [0, -1, 1, Int64.min, Int64.max, -9_000_000_000]
        var decoder = WebDAVMuxDecoder()
        var bytes: [UInt8] = []
        for id in ids {
            bytes += try WebDAVMux.encodeFrame(WebDAVFrame(clientID: id, data: [0x5A]))
        }
        let frames = try decoder.feed(bytes)
        #expect(frames.map(\.clientID) == ids)
    }

    @Test func encodeFrameRejectsPayloadOverUInt16() {
        let frame = WebDAVFrame(clientID: 1, data: [UInt8](repeating: 0x41, count: WebDAVFrame.maxPayloadBytes + 1))
        #expect(throws: WireError.limitExceeded("webdav frame 65536")) {
            try WebDAVMux.encodeFrame(frame)
        }
    }

    @Test func encodeFrameAcceptsMaximumPayload() throws {
        let payload = [UInt8](repeating: 0x41, count: WebDAVFrame.maxPayloadBytes)
        let bytes = try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 3, data: payload))
        #expect(bytes.count == WebDAVMux.headerBytes + WebDAVFrame.maxPayloadBytes)
        var decoder = WebDAVMuxDecoder()
        let frames = try decoder.feed(bytes)
        #expect(frames.count == 1)
        #expect(frames[0].data == payload)
    }

    @Test func encodeFramesSplitsOversizedChunks() throws {
        // A 64 KiB engine chunk (65536) is one byte over the u16 limit.
        let chunk = (0 ..< 65_536).map { UInt8(truncatingIfNeeded: $0) }
        let frames = WebDAVMux.encodeFrames(clientID: 5, data: chunk)
        #expect(frames.count == 2)
        #expect(frames[0].count == WebDAVMux.headerBytes + WebDAVFrame.maxPayloadBytes)
        #expect(frames[1].count == WebDAVMux.headerBytes + 1)

        // The guest sees the original byte stream after demuxing.
        var decoder = WebDAVMuxDecoder()
        let decoded = try decoder.feed(join(frames))
        #expect(decoded.count == 2)
        #expect(decoded[0].data + decoded[1].data == chunk)
        #expect(decoded.allSatisfy { $0.clientID == 5 })
    }

    @Test func encodeFramesExactMultiple() {
        let chunk = [UInt8](repeating: 0x7F, count: WebDAVFrame.maxPayloadBytes * 2)
        let frames = WebDAVMux.encodeFrames(clientID: 1, data: chunk)
        #expect(frames.count == 2)
        #expect(WebDAVMux.encodeFrames(clientID: 1, data: []).count == 1)  // EOF
    }

    @Test func encoderSplittingRoundTripsThroughDemuxer() throws {
        let chunk = (0 ..< 200_000).map { UInt8(truncatingIfNeeded: $0) }
        let frames = WebDAVMux.encodeFrames(WebDAVFrame(clientID: 77, data: chunk))
        #expect(frames.count == 4)  // 65535 + 65535 + 65535 + 3395
        var decoder = WebDAVMuxDecoder()
        var payload: [UInt8] = []
        for frame in frames {
            for decoded in try decoder.feed(frame) {
                #expect(decoded.clientID == 77)
                payload += decoded.data
            }
        }
        #expect(payload == chunk)
    }

    @Test func decoderKeepsPendingBoundedWhenFramesArePartial() throws {
        // One frame whose payload is dribbled in: pending grows only until the
        // frame completes, and memory never exceeds the documented cap.
        var decoder = WebDAVMuxDecoder()
        let wire = try WebDAVMux.encodeFrame(WebDAVFrame(clientID: 1, data: [UInt8](repeating: 0, count: 1000)))
        var frames: [WebDAVFrame] = []
        for (index, byte) in wire.enumerated() {
            frames += try decoder.feed([byte])
            #expect(decoder.pendingByteCount <= WebDAVMuxDecoder.maxPendingBytes)
            if index == wire.count - 2 { #expect(frames.isEmpty) }
        }
        #expect(frames.count == 1)
    }

    @Test func decoderRejectsTruncatedHeaderCleanly() throws {
        var decoder = WebDAVMuxDecoder()
        // Nine bytes of a header: nothing complete yet, nothing thrown.
        #expect(try decoder.feed([UInt8](repeating: 0, count: 9)).isEmpty)
        #expect(decoder.pendingByteCount == 9)
        // Completing the header with size 0 yields EOF.
        let frames = try decoder.feed([0])
        #expect(frames == [WebDAVFrame(clientID: 0, data: [])])
    }

    @Test func decoderHandlesRandomGarbageWithoutUnboundedGrowth() throws {
        var decoder = WebDAVMuxDecoder()
        var generator = SplitMix64(seed: 0xDEAD_BEEF)
        for _ in 0 ..< 256 {
            let count = Int(generator.next() % 4096)
            let bytes = (0 ..< count).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
            _ = try decoder.feed(bytes)
            #expect(decoder.pendingByteCount <= WebDAVMuxDecoder.maxPendingBytes)
        }
    }

    @Test func resetDropsPendingBytes() throws {
        var decoder = WebDAVMuxDecoder()
        _ = try decoder.feed([0, 0, 0, 0, 0, 0, 0, 0, 1])
        #expect(decoder.pendingByteCount == 9)
        decoder.reset()
        #expect(decoder.pendingByteCount == 0)
    }
}

/// Tiny deterministic PRNG so fuzz-ish tests don't depend on SystemRandomNumberGenerator.
private struct SplitMix64 {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
