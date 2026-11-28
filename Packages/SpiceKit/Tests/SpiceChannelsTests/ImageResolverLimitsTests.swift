import Testing
@testable import SpiceChannels
import SpiceCodecs
@testable import SpiceWire

/// Regression tests for SEC-03/CORE-11 in `ImageResolver`: the declared `glz_data_size`
/// of a ZLIB-GLZ image is bounded by the image descriptor before inflating.
@Suite("Image resolver limits")
struct ImageResolverLimitsTests {
    private func descriptor(width: UInt32, height: UInt32) -> ImageDescriptor {
        ImageDescriptor(id: 1, rawType: ImageType.zlibGLZRGB.rawValue, flags: [], width: width, height: height)
    }

    @Test func glzStreamBoundIsDerivedFromTheDescriptor() {
        // At most 4 literal bytes per pixel (3 colour + 1 alpha) plus the 33-byte header.
        #expect(ImageResolver.maxGLZStreamBytes(descriptor(width: 16, height: 16)) == 16 * 16 * 4 + 64)
        // An empty descriptor falls back to the codec ceiling instead of underflowing.
        #expect(ImageResolver.maxGLZStreamBytes(descriptor(width: 0, height: 0))
                == CodecLimits.maxPixels * 4 + 64)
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
        } catch let error as ImageResolveError {
            #expect(error == .codec(.tooLarge(width: 16, height: 16)))
        }
    }
}
