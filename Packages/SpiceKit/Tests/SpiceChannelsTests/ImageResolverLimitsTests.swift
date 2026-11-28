import Testing
@testable import SpiceChannels
import SpiceCodecs
@testable import SpiceWire

#if canImport(Compression)
import Compression
#endif

/// Regression tests for SEC-03/CORE-11 in `ImageResolver`: the declared `glz_data_size`
/// of a ZLIB-GLZ image is bounded by the image descriptor before inflating, and the bound
/// covers every legal GLZ stream (including literal-heavy RGBA streams, which carry a
/// control byte per literal run in each pass — see QA-01/Q2).
@Suite("Image resolver limits")
struct ImageResolverLimitsTests {
    private func descriptor(width: UInt32, height: UInt32) -> ImageDescriptor {
        ImageDescriptor(id: 1, rawType: ImageType.zlibGLZRGB.rawValue, flags: [], width: width, height: height)
    }

    @Test func glzStreamBoundCoversTheLiteralHeavyRGBACase() {
        // 4.25 bytes/pixel + 1 KiB: safer than the exact 4.0625·px + 33 worst case.
        for (width, height) in [(16, 16), (64, 64), (256, 256), (320, 200)] {
            let pixels = width * height
            #expect(ImageResolver.maxGLZStreamBytes(descriptor(width: UInt32(width), height: UInt32(height)))
                    == pixels * 17 / 4 + 1024)
            // The exact literal-only RGBA worst case (two passes, one control byte per run
            // of up to 32 pixels) must fit with room to spare.
            let runs = (pixels + 31) / 32
            let literalWorstCase = 33 + runs * (1 + 96) + runs * (1 + 32)
            #expect(literalWorstCase <= ImageResolver.maxGLZStreamBytes(pixelCount: pixels))
        }
        // An empty descriptor falls back to the codec ceiling instead of underflowing.
        #expect(ImageResolver.maxGLZStreamBytes(descriptor(width: 0, height: 0))
                == ImageResolver.maxGLZStreamBytes(pixelCount: CodecLimits.maxPixels))
    }

    @Test func oversizedGLZDataSizeIsRejectedBeforeInflating() throws {
        var resolver = ImageResolver(pixmapCacheBudget: 0)
        let descriptor = descriptor(width: 16, height: 16)
        let declared = UInt32(ImageResolver.maxGLZStreamBytes(descriptor) + 1)
        let image = Image(descriptor: descriptor,
                          payload: .zlibGLZRGB(glzDataSize: declared, data: [0x78, 0x9C, 0, 0, 0, 0][...]))
        do {
            _ = try resolver.resolve(image, surface: { _ in nil })
            Issue.record("expected the declared glz_data_size to be rejected")
        } catch let error {
            // `resolve` only throws `ImageResolveError`, so this catch is exhaustive here.
            #expect(error == .codec(.tooLarge(width: 16, height: 16)))
        }
    }

    #if canImport(Compression)
    // MARK: - Positive ZLIB-GLZ path

    private func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
         UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    /// Literal-only RGBA (`LZ_IMAGE_TYPE_RGBA`, kind 9) GLZ stream: a 33-byte header, the
    /// 3-byte B,G,R colour pass and the 1-byte alpha pass, with literal runs of at most 32
    /// pixels (control byte + up to 96/32 bytes). This is the shape spice-server's GLZ
    /// encoder produces for incompressible RGBA content.
    private func literalRGBAGLZStream(width: Int, height: Int) -> [UInt8] {
        let pixels = width * height
        var stream = be32(0x2020_5A4C)  // magic
        stream += be32(0x0001_0001)  // version
        stream += [0x19]  // top-down (0x10) + RGBA (9)
        stream += be32(UInt32(width))
        stream += be32(UInt32(height))
        stream += be32(UInt32(width * 4))  // stride is ignored; rows are width pixels
        stream += be32(0)  // image id high
        stream += be32(1)  // image id low
        stream += be32(0)  // window head distance
        for pass in 0..<2 {
            var pixel = 0
            while pixel < pixels {
                let run = min(32, pixels - pixel)
                stream.append(UInt8(run - 1))
                for index in pixel..<(pixel + run) {
                    if pass == 0 {
                        stream += [UInt8(truncatingIfNeeded: index), UInt8(truncatingIfNeeded: index * 3),
                                   UInt8(truncatingIfNeeded: index * 5)]
                    } else {
                        stream.append(UInt8(truncatingIfNeeded: 255 - (index & 0x7F)))
                    }
                }
                pixel += run
            }
        }
        return stream
    }

    private func rawDeflate(_ input: [UInt8]) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: input.count + input.count / 8 + 1024)
        let written = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { sink in
                compression_encode_buffer(sink.baseAddress!, sink.count, source.baseAddress!, source.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        return Array(output.prefix(written))
    }

    /// zlib wrapper as expected by `Zlib.inflate`: 2-byte header + raw deflate + Adler-32.
    private func zlibWrapped(_ input: [UInt8]) -> [UInt8] {
        [0x78, 0x9C] + rawDeflate(input) + [0, 0, 0, 0]
    }

    @Test(arguments: zip([64, 256, 320], [64, 256, 200]))
    func legalRGBALiteralZLIBGLZImagesResolve(width: Int, height: Int) throws {
        let stream = literalRGBAGLZStream(width: width, height: height)
        // The bound must accept the stream declared by the wire (the reported regression).
        #expect(stream.count <= ImageResolver.maxGLZStreamBytes(descriptor(width: UInt32(width), height: UInt32(height))))
        let wrapped = zlibWrapped(stream)
        let image = Image(descriptor: descriptor(width: UInt32(width), height: UInt32(height)),
                          payload: .zlibGLZRGB(glzDataSize: UInt32(stream.count), data: wrapped[...]))
        var resolver = ImageResolver(pixmapCacheBudget: 0)
        let decoded = try resolver.resolve(image, surface: { _ in nil })
        #expect(decoded.width == width)
        #expect(decoded.height == height)
        #expect(decoded.hasAlpha)
        // Colour pixel 0 is B=0,G=0,R=0 and alpha 255; pixel 1 is B=1,G=3,R=5, alpha 254.
        #expect(decoded.pixels[0] == 0xFF00_0000)
        #expect(decoded.pixels[1] == 0xFE05_0301)
    }
    #endif
}
