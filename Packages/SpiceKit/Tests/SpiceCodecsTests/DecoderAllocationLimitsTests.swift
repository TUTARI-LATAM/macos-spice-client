import Foundation
import Testing
@testable import SpiceCodecs

#if canImport(Compression)
import Compression
#endif

#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif

/// Regression tests for SEC-03: decoders must validate the sizes declared in the wire
/// header before reserving or growing large buffers, so a small hostile message cannot
/// force a multi-hundred-MiB allocation.
///
/// The hostile-header tests below assert the rejection path (the pre-fix code also threw,
/// after preallocating). `decoderReservationsAreBoundedByDataNotDeclaredSizes` asserts the
/// reservation/growth hints themselves are payload-bounded, which is the behaviour that
/// actually changed (QA-01/Q9).
@Suite("Decoder allocation limits")
struct DecoderAllocationLimitsTests {
    // MARK: - LZ4

    @Test func lz4DeclaredSizeIsRejectedWhenTheBlockCannotProduceIt() {
        // Five bytes cannot expand to 64 MiB; the tiny payload fails without the declared
        // reservation ever being made (the reservation hint is asserted below).
        #expect(throws: CodecError.self) {
            try LZ4Decoder.decompress([0xFF, 0xFF, 0xFF, 0xFF, 0xFF][...], uncompressedSize: 64 * 1024 * 1024)
        }
        // The absolute ceiling is still enforced.
        #expect(throws: CodecError.self) {
            try LZ4Decoder.decompress([][...], uncompressedSize: LZ4Decoder.maxUncompressedSize + 1)
        }
    }

    @Test func lz4ImageWithEmptyPayloadDoesNotReserveTheDescriptorSize() {
        // top-down + 32BIT format, then one empty LZ4 block.
        let data: [UInt8] = [1, 8, 0, 0, 0, 0]
        #expect(throws: CodecError.self) {
            try LZ4ImageDecoder.decode(data[...], width: 8000, height: 8000)
        }
    }

    // MARK: - Reservation bounds (QA-01/Q9)

    /// Up-front reservations must be bounded by the payload/encoded data, never by a size
    /// declared in a tiny message. Pre-fix, these were the declared sizes themselves.
    @Test func decoderReservationsAreBoundedByDataNotDeclaredSizes() {
        #expect(LZ4Decoder.initialOutputReservation(uncompressedSize: 64 * 1024 * 1024, inputCount: 5)
                == 5 * 255 + 16)
        // A small declared size still wins over a large payload hint.
        #expect(LZ4Decoder.initialOutputReservation(uncompressedSize: 1024, inputCount: 1 << 20) == 1024)
        #expect(LZ4ImageDecoder.initialRawReservation(total: 8000 * 8000 * 4, encodedCount: 6) == 6 * 255 + 16)
        #expect(QUICDecoder.initialOutputReservation(pixelCount: 8192 * 8192) == 64 * 1024)
        #expect(GLZDecoder.initialOutputReservation(pixelCount: 16_384 * 4096, streamBytes: 33) == 33 * 255)
        #if canImport(Compression)
        // Inflate starts with one chunk regardless of the declared size.
        #expect(Zlib.initialOutputReservation(expectedSize: 256 * 1024 * 1024) == 64 * 1024)
        // The zlib ceiling must accept a legal maximal RGBA GLZ stream (~272 MiB, see QA-01/Q2).
        let maxRGBAGLZStream = Int64(CodecLimits.maxPixels) * 17 / 4 + 1024
        #expect(Int64(Zlib.maxOutputSize) >= maxRGBAGLZStream)
        #endif
    }

    // MARK: - ZLIB-GLZ

    #if canImport(Compression)
    private func rawDeflate(_ input: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: max(64, input.count + 64))
        let written = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { sink in
                compression_encode_buffer(sink.baseAddress!, sink.count, source.baseAddress!, source.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        return Array(output.prefix(written))
    }

    /// The decoder expects a zlib wrapper: 2-byte header + raw deflate + 4-byte Adler-32.
    private func zlibWrapped(_ input: [UInt8]) -> [UInt8] {
        [0x78, 0x9C] + rawDeflate(input) + [0, 0, 0, 0]
    }

    @Test func zlibInflatesLegalData() throws {
        let original = (0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        let inflated = try Zlib.inflate(zlibWrapped(original)[...], expectedSize: original.count)
        #expect(inflated == original)
    }

    @Test func zlibDeclaredHugeSizeFromATinyBodyIsRejectedBeforeAllocating() {
        let tiny = zlibWrapped([1, 2, 3, 4])
        // A few compressed bytes cannot inflate to hundreds of MiB (DEFLATE max expansion
        // is 1032:1), so the declared size is impossible and rejected up front.
        #expect(throws: CodecError.self) {
            try Zlib.inflate(tiny[...], expectedSize: 256 * 1024 * 1024)
        }
        // Truncated body that really declares more than it produces also fails cleanly.
        let body = zlibWrapped((0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        #expect(throws: CodecError.self) {
            try Zlib.inflate(body.prefix(20)[...], expectedSize: 4096)
        }
    }
    #endif

    // MARK: - QUIC

    private func quicWord(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
         UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 24)]
    }

    @Test func quicHeaderDeclaringMaximalPixelsWithNoBodyDoesNotAllocateTheOutput() {
        // 20-byte header: 8192×8192 is exactly the 64 Mi-pixel budget, i.e. a 256 MiB BGRA
        // output. No rows are encoded, so decoding must stop almost immediately.
        let header = quicWord(0x4349_5551) + quicWord(0) + quicWord(QUICDecoder.ImageKind.rgb32.rawValue)
            + quicWord(8192) + quicWord(8192)
        #expect(throws: CodecError.self) { try QUICDecoder.decode(header[...]) }
    }

    @Test func quicOverThePixelBudgetIsRejected() {
        let header = quicWord(0x4349_5551) + quicWord(0) + quicWord(QUICDecoder.ImageKind.rgb32.rawValue)
            + quicWord(16_384) + quicWord(16_384)
        #expect(throws: CodecError.tooLarge(width: 16_384, height: 16_384)) {
            try QUICDecoder.decode(header[...])
        }
    }

    // MARK: - GLZ

    private func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
         UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    /// GLZ is not covered by the reference fixtures, so build one literal/match image from
    /// the documented format to prove the incremental output allocation still decodes.
    @Test func glzStillDecodesAfterTheIncrementalAllocationChange() throws {
        var stream = be32(0x2020_5A4C)  // magic
        stream += be32(0x0001_0001)  // version
        stream += [0x18]  // top-down + rgb32
        stream += be32(4)  // width
        stream += be32(2)  // height
        stream += be32(16)  // stride (ignored; rows are width pixels)
        stream += be32(0)  // id high
        stream += be32(1)  // id low
        stream += be32(0)  // window head distance
        stream += [1]  // literal run of 2 pixels (3 bytes B,G,R each)
        stream += [0x11, 0x22, 0x33]
        stream += [0x44, 0x55, 0x66]
        stream += [0xC0, 0x00, 0x00]  // match: length 6, offset 1 (repeat the previous pixel)
        var decoder = GLZDecoder()
        let image = try decoder.decode(stream[...])
        #expect(image.width == 4)
        #expect(image.height == 2)
        let first: UInt32 = 0xFF33_2211
        let second: UInt32 = 0xFF66_5544
        #expect(image.pixels == [first, second, second, second, second, second, second, second])
    }

    @Test func glzHeaderDeclaringMaximalPixelsWithNoBodyDoesNotAllocateTheOutput() {
        var stream = be32(0x2020_5A4C)
        stream += be32(0x0001_0001)
        stream += [0x18]
        stream += be32(16_384)
        stream += be32(4096)  // 64 Mi pixels = 256 MiB output
        stream += be32(16_384 * 4)
        stream += be32(0)
        stream += be32(1)
        stream += be32(0)
        var decoder = GLZDecoder()
        #expect(throws: CodecError.self) { try decoder.decode(stream[...]) }
    }

    // MARK: - JPEG

    #if canImport(ImageIO) && canImport(CoreGraphics)
    private func makeJPEG(width: Int, height: Int) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0x80, count: width * height * 4)
        let image: CGImage? = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return nil }
            return context.makeImage()
        }
        let image2 = try #require(image)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image2, nil)
        #expect(CGImageDestinationFinalize(destination))
        return Array(data as Data)
    }

    /// Rewrites the dimensions in the JPEG SOF marker without touching the entropy data.
    private func withDeclaredDimensions(_ jpeg: [UInt8], width: UInt16, height: UInt16) -> [UInt8] {
        var bytes = jpeg
        var index = 2  // skip SOI
        while index + 9 < bytes.count {
            guard bytes[index] == 0xFF else { index += 1; continue }
            let marker = bytes[index + 1]
            if (0xC0...0xC3).contains(marker) || (0xC5...0xC7).contains(marker)
                || (0xC9...0xCB).contains(marker) || (0xCD...0xCF).contains(marker) {
                // marker, length(2), precision(1), height(2), width(2)
                bytes[index + 5] = UInt8(truncatingIfNeeded: height >> 8)
                bytes[index + 6] = UInt8(truncatingIfNeeded: height)
                bytes[index + 7] = UInt8(truncatingIfNeeded: width >> 8)
                bytes[index + 8] = UInt8(truncatingIfNeeded: width)
                return bytes
            }
            guard index + 4 <= bytes.count else { break }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            index += 2 + max(2, length)
        }
        return bytes
    }

    @Test func jpegStillDecodesAfterTheDimensionPreCheck() throws {
        let jpeg = try makeJPEG(width: 8, height: 8)
        let image = try JPEGDecoder.decode(jpeg[...])
        #expect(image.width == 8)
        #expect(image.height == 8)
    }

    @Test func jpegDeclaredOversizeIsRejectedBeforeImageIODecodes() throws {
        let jpeg = try makeJPEG(width: 8, height: 8)
        // Within the per-dimension cap but 81 M pixels, over the 64 Mi-pixel budget. The
        // SOF header is patched in place; ImageIO still reports these dimensions.
        let hostile = withDeclaredDimensions(jpeg, width: 9000, height: 9000)
        #expect(throws: CodecError.tooLarge(width: 9000, height: 9000)) {
            try JPEGDecoder.decode(hostile[...])
        }
    }
    #endif
}
