#if canImport(Compression)
import Compression

/// zlib (RFC 1950) inflate for `ZLIB_GLZ_RGB`, via Apple's Compression framework, which
/// handles raw deflate: the 2-byte zlib header and the Adler-32 trailer are stripped.
///
/// The declared output size comes from the wire (`glz_data_size`) and is hostile input. It
/// is validated against the payload and inflated incrementally, so a 12-byte message that
/// declares 256 MiB can never make this function reserve 256 MiB (CORE-11/SEC-03).
public enum Zlib {
    /// DEFLATE cannot expand by more than 1032:1 (zlib documentation), so a declared size
    /// above this bound is impossible for the payload and is rejected before any work.
    static let maxExpansionRatio = 1032
    /// Largest inflated stream we accept at all. A 64 Mi-pixel RGBA GLZ image is
    /// `4.0625 * px + 33` bytes (colour and alpha literal passes plus one control byte per
    /// run of up to 32 pixels), ≈272 MiB, so this ceiling uses 5 bytes/pixel for slack.
    static let maxOutputSize = CodecLimits.maxPixels * 5 + 1024
    /// Inflation chunk; bounds transient memory independently of the declared size.
    private static let chunkSize = 64 * 1024

    /// Up-front reservation for the inflated output: one chunk, regardless of the declared
    /// size. The rest grows with the bytes actually produced.
    static func initialOutputReservation(expectedSize: Int) -> Int {
        max(0, min(expectedSize, chunkSize))
    }

    public static func inflate(_ data: ArraySlice<UInt8>, expectedSize: Int) throws(CodecError) -> [UInt8] {
        guard expectedSize > 0, expectedSize <= maxOutputSize else { throw .corrupt("zlib size") }
        guard data.count > 6, data[data.startIndex] & 0x0F == 8 else { throw .corrupt("zlib header") }
        let body = data[(data.startIndex + 2)..<(data.endIndex - 4)]
        // A body that cannot possibly inflate to the declared size is rejected up front.
        guard expectedSize <= body.count * maxExpansionRatio + 64 else { throw .corrupt("zlib size") }

        var output = [UInt8]()
        // Grow with the data that is actually produced instead of trusting the header.
        output.reserveCapacity(Self.initialOutputReservation(expectedSize: expectedSize))

        var stream = compression_stream(dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
                                        dst_size: 0,
                                        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                                        src_size: 0,
                                        state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw .corrupt("zlib init")
        }
        defer { compression_stream_destroy(&stream) }

        var destination = [UInt8](repeating: 0, count: chunkSize)
        var complete = false
        var overflowed = false
        body.withUnsafeBufferPointer { source in
            stream.src_ptr = source.baseAddress!
            stream.src_size = source.count
            destination.withUnsafeMutableBufferPointer { sink in
                while true {
                    stream.dst_ptr = sink.baseAddress!
                    stream.dst_size = sink.count
                    let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    let produced = sink.count - stream.dst_size
                    if produced > 0 {
                        if output.count + produced > expectedSize {
                            overflowed = true
                            return
                        }
                        output.append(contentsOf: UnsafeBufferPointer(start: sink.baseAddress, count: produced))
                    }
                    if status == COMPRESSION_STATUS_END {
                        complete = true
                        return
                    }
                    if status == COMPRESSION_STATUS_ERROR { return }
                    // Truncated input: no bytes consumed and no output left to produce.
                    if stream.src_size == 0, produced == 0 { return }
                }
            }
        }
        guard !overflowed, complete else { throw .corrupt("zlib inflate") }
        guard output.count == expectedSize else { throw .corrupt("zlib inflate \(output.count) != \(expectedSize)") }
        return output
    }
}
#endif
