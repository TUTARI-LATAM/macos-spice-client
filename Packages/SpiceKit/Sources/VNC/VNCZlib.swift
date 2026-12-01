import Foundation

#if canImport(Compression)
import Compression

/// Bounded RFC 1950 (zlib) codec used by the extended clipboard pseudo-encoding.
///
/// RFB's extended clipboard calls the compressed blob a "Zlib stream", which in
/// practice means the RFC 1950 wrapper produced by zlib's `compress()` (2-byte header,
/// raw DEFLATE body, Adler-32 trailer). Apple's Compression framework only handles the
/// raw DEFLATE body (`COMPRESSION_ZLIB` is RFC 1951), so this type adds/strips the
/// wrapper itself. Decoding accepts a bare DEFLATE stream as well, because some
/// implementations omit the wrapper.
///
/// Decompression is bounded: a hostile server cannot make the client allocate more
/// than `maxOutput` bytes (zip-bomb protection), and every byte produced is checked
/// against that bound while inflating.
enum VNCZlib {
    /// Transient buffer for the streaming API, independent of the declared size.
    private static let chunkSize = 64 * 1024
    /// zlib's maximum useful DEFLATE block size for Adler-32 accumulation.
    private static let adlerChunk = 5_552

    /// Compresses `data` into an RFC 1950 zlib stream.
    static func compress(_ data: Data) throws -> Data {
        let raw = try process(data, operation: COMPRESSION_STREAM_ENCODE, maxOutput: nil).output
        var wrapped = Data()
        wrapped.reserveCapacity(raw.count + 6)
        // 0x78 0x9C: DEFLATE, 32 KiB window, default compression, no preset dictionary.
        wrapped.append(0x78)
        wrapped.append(0x9C)
        wrapped.append(raw)
        var adler = adler32(data).bigEndian
        withUnsafeBytes(of: &adler) { wrapped.append(contentsOf: $0) }
        return wrapped
    }

    /// Decompresses a zlib-wrapped or bare-DEFLATE stream, producing at most
    /// `maxOutput` bytes.
    static func decompress(_ data: Data, maxOutput: Int) throws -> Data {
        guard maxOutput > 0 else {
            throw VNCError.compressionFailure("invalid output limit \(maxOutput)")
        }
        guard !data.isEmpty else {
            throw VNCError.compressionFailure("empty zlib stream")
        }
        if let headerLength = zlibHeaderLength(data) {
            let body = Data(data.dropFirst(headerLength))
            guard body.count >= 4 else {
                throw VNCError.compressionFailure("truncated zlib trailer")
            }
            let deflated = Data(body.dropLast(4))
            let result = try process(deflated, operation: COMPRESSION_STREAM_DECODE, maxOutput: maxOutput)
            guard result.complete else {
                throw VNCError.compressionFailure("truncated zlib stream")
            }
            let expected = data.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard adler32(result.output) == expected else {
                throw VNCError.compressionFailure("zlib checksum mismatch")
            }
            return result.output
        }
        let result = try process(data, operation: COMPRESSION_STREAM_DECODE, maxOutput: maxOutput)
        guard result.complete else {
            throw VNCError.compressionFailure("truncated deflate stream")
        }
        return result.output
    }

    /// Returns 2 when `data` starts with a valid RFC 1950 header, else `nil`.
    static func zlibHeaderLength(_ data: Data) -> Int? {
        guard data.count >= 2 else { return nil }
        let cmf = Int(data[data.startIndex])
        let flg = Int(data[data.startIndex + 1])
        guard cmf & 0x0F == 8 else { return nil } // DEFLATE compression method
        guard cmf >> 4 <= 7 else { return nil } // window size ≤ 32 KiB
        guard (cmf << 8 | flg) % 31 == 0 else { return nil }
        guard flg & 0x20 == 0 else { return nil } // no preset dictionary
        return 2
    }

    /// Adler-32 as specified by RFC 1950.
    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt64 = 1
        var b: UInt64 = 0
        var index = data.startIndex
        let end = data.endIndex
        while index < end {
            let chunkEnd = min(index + adlerChunk, end)
            while index < chunkEnd {
                a += UInt64(data[index])
                b += a
                index += 1
            }
            a %= 65_521
            b %= 65_521
        }
        return UInt32(b) << 16 | UInt32(a)
    }

    private struct ProcessResult {
        let output: Data
        let complete: Bool
    }

    private static func process(
        _ data: Data,
        operation: compression_stream_operation,
        maxOutput: Int?
    ) throws -> ProcessResult {
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw VNCError.compressionFailure("Compression stream init")
        }
        defer { compression_stream_destroy(&stream) }

        var output = Data()
        var destination = [UInt8](repeating: 0, count: chunkSize)
        var failure: VNCError?
        var complete = false
        var overflow = false

        data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) in
            guard let source = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                failure = .compressionFailure("empty source buffer")
                return
            }
            stream.src_ptr = source
            stream.src_size = data.count
            destination.withUnsafeMutableBufferPointer { sink in
                while true {
                    guard let destinationStart = sink.baseAddress else {
                        failure = .compressionFailure("empty destination buffer")
                        return
                    }
                    stream.dst_ptr = destinationStart
                    stream.dst_size = sink.count
                    let status = compression_stream_process(
                        &stream,
                        Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                    )
                    let produced = sink.count - stream.dst_size
                    if produced > 0 {
                        if let maxOutput, output.count + produced > maxOutput {
                            overflow = true
                            return
                        }
                        output.append(contentsOf: UnsafeBufferPointer(start: destinationStart, count: produced))
                    }
                    if status == COMPRESSION_STATUS_END {
                        complete = true
                        return
                    }
                    if status == COMPRESSION_STATUS_ERROR {
                        failure = .compressionFailure("Compression stream error")
                        return
                    }
                    if stream.src_size == 0, produced == 0 {
                        return
                    }
                }
            }
        }
        if let failure {
            throw failure
        }
        if overflow {
            throw VNCError.compressionFailure("zlib output exceeds limit")
        }
        return ProcessResult(output: output, complete: complete)
    }
}
#else
/// Compression framework is unavailable: extended clipboard text cannot be encoded.
enum VNCZlib {
    static func compress(_ data: Data) throws -> Data {
        throw VNCError.compressionFailure("Compression framework unavailable")
    }

    static func decompress(_ data: Data, maxOutput: Int) throws -> Data {
        throw VNCError.compressionFailure("Compression framework unavailable")
    }

    static func adler32(_ data: Data) -> UInt32 {
        0
    }
}
#endif
