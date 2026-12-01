import Foundation

/// An RFB `PIXEL_FORMAT` (16 bytes on the wire).
///
/// The server's natural format is reported in `ServerInit`; the client immediately
/// sends `SetPixelFormat` with ``bgra32`` and all framebuffer updates are then
/// decoded in that format. The value of a 32-bit pixel with red shift 16, green
/// shift 8, blue shift 0 and little-endian byte order is `0x00RRGGBB`, which in
/// memory is `B G R X` — the byte order CoreGraphics/Metal expects for a
/// `.noneSkipFirst`/opaque BGRA texture.
public struct RFBPixelFormat: Sendable, Equatable {
    public let bitsPerPixel: UInt8
    public let depth: UInt8
    public let isBigEndian: Bool
    public let isTrueColor: Bool
    public let redMax: UInt16
    public let greenMax: UInt16
    public let blueMax: UInt16
    public let redShift: UInt8
    public let greenShift: UInt8
    public let blueShift: UInt8

    public init(
        bitsPerPixel: UInt8,
        depth: UInt8,
        isBigEndian: Bool,
        isTrueColor: Bool,
        redMax: UInt16,
        greenMax: UInt16,
        blueMax: UInt16,
        redShift: UInt8,
        greenShift: UInt8,
        blueShift: UInt8
    ) {
        self.bitsPerPixel = bitsPerPixel
        self.depth = depth
        self.isBigEndian = isBigEndian
        self.isTrueColor = isTrueColor
        self.redMax = redMax
        self.greenMax = greenMax
        self.blueMax = blueMax
        self.redShift = redShift
        self.greenShift = greenShift
        self.blueShift = blueShift
    }

    /// The client's chosen format: 32 bpp, depth 24, little-endian true-colour, with
    /// red in bits 23–16, green in 15–8 and blue in 7–0 (BGRA byte order in memory).
    public static let bgra32 = RFBPixelFormat(
        bitsPerPixel: 32,
        depth: 24,
        isBigEndian: false,
        isTrueColor: true,
        redMax: 255,
        greenMax: 255,
        blueMax: 255,
        redShift: 16,
        greenShift: 8,
        blueShift: 0
    )

    /// Bytes per pixel as declared by the server (8, 16 or 32 only).
    public var bytesPerPixel: Int {
        Int(bitsPerPixel) / 8
    }

    /// Decodes a `PIXEL_FORMAT` and rejects formats the client cannot interpret.
    public init(decoding reader: inout RFBByteReader) throws(RFBDecodingError) {
        let bitsPerPixel = try reader.readU8()
        let depth = try reader.readU8()
        let bigEndian = try reader.readU8()
        let trueColor = try reader.readU8()
        let redMax = try reader.readU16()
        let greenMax = try reader.readU16()
        let blueMax = try reader.readU16()
        let redShift = try reader.readU8()
        let greenShift = try reader.readU8()
        let blueShift = try reader.readU8()
        try reader.skip(3)
        try Self.validate(
            bitsPerPixel: bitsPerPixel,
            depth: depth,
            isTrueColor: trueColor != 0,
            redMax: redMax,
            greenMax: greenMax,
            blueMax: blueMax,
            redShift: redShift,
            greenShift: greenShift,
            blueShift: blueShift
        )
        self.init(
            bitsPerPixel: bitsPerPixel,
            depth: depth,
            isBigEndian: bigEndian != 0,
            isTrueColor: trueColor != 0,
            redMax: redMax,
            greenMax: greenMax,
            blueMax: blueMax,
            redShift: redShift,
            greenShift: greenShift,
            blueShift: blueShift
        )
    }

    /// Encodes this format into a `RFBByteWriter` (16 bytes).
    public func encode(to writer: inout RFBByteWriter) {
        writer.writeU8(bitsPerPixel)
        writer.writeU8(depth)
        writer.writeU8(isBigEndian ? 1 : 0)
        writer.writeU8(isTrueColor ? 1 : 0)
        writer.writeU16(redMax)
        writer.writeU16(greenMax)
        writer.writeU16(blueMax)
        writer.writeU8(redShift)
        writer.writeU8(greenShift)
        writer.writeU8(blueShift)
        writer.writeZeros(3)
    }

    private static func validate(
        bitsPerPixel: UInt8,
        depth: UInt8,
        isTrueColor: Bool,
        redMax: UInt16,
        greenMax: UInt16,
        blueMax: UInt16,
        redShift: UInt8,
        greenShift: UInt8,
        blueShift: UInt8
    ) throws(RFBDecodingError) {
        guard bitsPerPixel == 8 || bitsPerPixel == 16 || bitsPerPixel == 32 else {
            throw .invalidValue("bits-per-pixel \(bitsPerPixel)")
        }
        guard depth > 0, depth <= 32, depth <= bitsPerPixel else {
            throw .invalidValue("depth \(depth) for \(bitsPerPixel) bpp")
        }
        if isTrueColor {
            guard redMax > 0, greenMax > 0, blueMax > 0 else {
                throw .invalidValue("true-colour maximum is zero")
            }
            for shift in [redShift, greenShift, blueShift] where shift >= bitsPerPixel {
                throw .invalidValue("colour shift \(shift) for \(bitsPerPixel) bpp")
            }
        }
    }
}
