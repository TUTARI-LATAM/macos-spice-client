import Foundation

/// Errors raised while decoding untrusted RFB wire data.
public enum RFBDecodingError: Error, Equatable, Sendable {
    /// The buffer ended before the field was complete.
    case truncated(needed: Int, available: Int)
    /// A field contains a value outside what this implementation accepts.
    case invalidValue(String)
}

/// Big-endian reader over an immutable RFB payload.
///
/// RFB is big-endian for all fixed-width integers (pixel *values* follow the
/// negotiated `PIXEL_FORMAT` instead, but this client always requests 32 bpp
/// little-endian true-colour, so pixel values are read as opaque 4-byte groups).
/// Every read is bounds-checked; there are no unchecked pointer casts.
public struct RFBByteReader: Sendable {
    private let bytes: [UInt8]
    private var offset: Int

    public init(_ data: Data) {
        bytes = Array(data)
        offset = 0
    }

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
        offset = 0
    }

    public var remaining: Int { bytes.count - offset }
    public var isAtEnd: Bool { offset == bytes.count }

    @inline(__always)
    private mutating func require(_ count: Int) throws(RFBDecodingError) {
        guard count >= 0, count <= bytes.count - offset else {
            throw .truncated(needed: count, available: max(0, bytes.count - offset))
        }
    }

    public mutating func readU8() throws(RFBDecodingError) -> UInt8 {
        try require(1)
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func readU16() throws(RFBDecodingError) -> UInt16 {
        try require(2)
        defer { offset += 2 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    public mutating func readU32() throws(RFBDecodingError) -> UInt32 {
        try require(4)
        defer { offset += 4 }
        return UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }

    public mutating func readS32() throws(RFBDecodingError) -> Int32 {
        Int32(bitPattern: try readU32())
    }

    public mutating func readData(count: Int) throws(RFBDecodingError) -> Data {
        try require(count)
        defer { offset += count }
        return Data(bytes[offset..<(offset + count)])
    }

    public mutating func skip(_ count: Int) throws(RFBDecodingError) {
        try require(count)
        offset += count
    }
}

/// Big-endian writer for RFB client messages.
public struct RFBByteWriter: Sendable {
    private var bytes: [UInt8] = []

    public init() {}

    public var count: Int { bytes.count }
    public var data: Data { Data(bytes) }

    public mutating func writeU8(_ value: UInt8) {
        bytes.append(value)
    }

    public mutating func writeU16(_ value: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    public mutating func writeU32(_ value: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    public mutating func writeS32(_ value: Int32) {
        writeU32(UInt32(bitPattern: value))
    }

    public mutating func writeData(_ data: Data) {
        bytes.append(contentsOf: data)
    }

    public mutating func writeZeros(_ count: Int) {
        bytes.append(contentsOf: repeatElement(0, count: max(0, count)))
    }
}
