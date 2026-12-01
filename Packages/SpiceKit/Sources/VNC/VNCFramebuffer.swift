import Foundation

/// Reusable BGRA framebuffer owned by ``VNCSession`` and read safely by the UI.
///
/// The client always asks the server for 32 bpp little-endian true-colour with red in
/// bits 23–16, green in 15–8 and blue in 7–0, so framebuffer updates arrive in exactly
/// this memory layout: one `UInt32` per pixel whose bytes are `B G R X`
/// (`0x00RRGGBB` little-endian). `X` is the unused high byte the server sends; it is
/// usually 0. Renderers must treat the texture as opaque (Metal `.noneSkipFirst`,
/// CoreGraphics `noneSkipFirst`), or copy pixels and force alpha themselves.
///
/// The session mutates the buffer while the UI reads it. All access goes through one
/// lock, so a UI thread may call ``withUnsafeBytes(_:)`` or ``copyPixels(in:)`` at any
/// time without copying the whole surface. The pointer handed to `withUnsafeBytes` is
/// only valid inside that closure.
///
/// Instances are created on connect and replaced on a `DesktopSize` change; the
/// session never mutates an instance after publishing a newer one, so a frame event's
/// framebuffer stays readable.
public final class VNCFramebuffer: @unchecked Sendable {
    /// Pixel bytes per pixel for the negotiated format.
    public static let bytesPerPixel = 4

    public let width: Int
    public let height: Int
    public let rowBytes: Int
    public let byteCount: Int

    // Every mutable access is guarded by `lock`; that invariant is what makes the
    // unchecked Sendable conformance safe. `lock` is never held across a suspension
    // (all methods are synchronous), so no reader can deadlock the session actor.
    private let lock = NSLock()
    private var storage: [UInt8]

    public var size: VNCSize { VNCSize(width: width, height: height) }

    /// Allocates a zeroed framebuffer, validating the configured safety limits.
    init(width: Int, height: Int, maxDimension: Int, maxBytes: Int) throws {
        guard width > 0, height > 0, width <= maxDimension, height <= maxDimension else {
            throw VNCError.framebufferTooLarge(width: width, height: height)
        }
        guard width <= Int.max / VNCFramebuffer.bytesPerPixel else {
            throw VNCError.framebufferTooLarge(width: width, height: height)
        }
        let rowBytes = width * VNCFramebuffer.bytesPerPixel
        guard height <= Int.max / rowBytes else {
            throw VNCError.framebufferTooLarge(width: width, height: height)
        }
        let byteCount = rowBytes * height
        guard byteCount <= maxBytes else {
            throw VNCError.framebufferTooLarge(width: width, height: height)
        }
        self.width = width
        self.height = height
        self.rowBytes = rowBytes
        self.byteCount = byteCount
        storage = [UInt8](repeating: 0, count: byteCount)
    }

    /// Gives read access to the whole BGRA buffer while holding the internal lock.
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try storage.withUnsafeBufferPointer { buffer in
            try body(UnsafeRawBufferPointer(buffer))
        }
    }

    /// Copies the pixels of `rect` (BGRA rows, tightly packed) for texture upload.
    ///
    /// Returns `nil` when the rectangle is empty or outside the framebuffer. Copying a
    /// dirty rectangle is cheap; callers should prefer it over copying the whole
    /// surface when the backend supports partial uploads.
    public func copyPixels(in rect: VNCRect) -> Data? {
        guard !rect.isEmpty, rect.isContained(in: size) else { return nil }
        let destinationRowBytes = rect.width * Self.bytesPerPixel
        var output = Data(count: destinationRowBytes * rect.height)
        var copied = true
        output.withUnsafeMutableBytes { destination in
            lock.lock()
            defer { lock.unlock() }
            storage.withUnsafeBytes { source in
                guard let destinationBase = destination.baseAddress,
                      let sourceBase = source.baseAddress else {
                    copied = false
                    return
                }
                for row in 0..<rect.height {
                    let sourceOffset = (rect.y + row) * rowBytes + rect.x * Self.bytesPerPixel
                    let destinationOffset = row * destinationRowBytes
                    destinationBase.advanced(by: destinationOffset)
                        .copyMemory(from: sourceBase.advanced(by: sourceOffset), byteCount: destinationRowBytes)
                }
            }
        }
        return copied ? output : nil
    }

    /// Copies the entire framebuffer (BGRA rows). Prefer ``copyPixels(in:)`` for
    /// incremental uploads.
    public func copyAllPixels() -> Data {
        copyPixels(in: VNCRect(size: size)) ?? Data()
    }

    /// Returns the packed little-endian pixel value (`0xXXRRGGBB`) at `(x, y)`.
    public func pixelValue(atX x: Int, y: Int) -> UInt32? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let offset = y * rowBytes + x * Self.bytesPerPixel
        return UInt32(storage[offset])
            | UInt32(storage[offset + 1]) << 8
            | UInt32(storage[offset + 2]) << 16
            | UInt32(storage[offset + 3]) << 24
    }

    /// Applies a complete raw rectangle; used by tests and by the update parser for
    /// small rectangles.
    func applyRaw(rect: VNCRect, pixels: Data) throws {
        guard !rect.isEmpty else {
            guard pixels.isEmpty else {
                throw VNCError.protocolError("raw data for an empty rectangle")
            }
            return
        }
        guard rect.isContained(in: size) else {
            throw VNCError.protocolError("raw rectangle outside the framebuffer")
        }
        let expected = rect.width * rect.height * Self.bytesPerPixel
        guard pixels.count == expected else {
            throw VNCError.protocolError("raw rectangle has \(pixels.count) bytes, expected \(expected)")
        }
        try applyRawChunk(rect: rect, offset: 0, bytes: pixels)
    }

    /// Applies the next chunk of a raw rectangle's pixel data.
    ///
    /// The update parser reads large rectangles in bounded chunks
    /// (``VNCLimits/maxRawChunkBytes``) and calls this with the byte offset into the
    /// rectangle, so a malicious or buggy server cannot force one huge allocation and
    /// memory use stays proportional to the framebuffer.
    func applyRawChunk(rect: VNCRect, offset: Int, bytes: Data) throws {
        guard !rect.isEmpty else {
            guard bytes.isEmpty else {
                throw VNCError.protocolError("raw data for an empty rectangle")
            }
            return
        }
        guard rect.isContained(in: size) else {
            throw VNCError.protocolError("raw rectangle outside the framebuffer")
        }
        let rectangleBytes = rect.width * rect.height * Self.bytesPerPixel
        guard offset >= 0, offset % Self.bytesPerPixel == 0, bytes.count % Self.bytesPerPixel == 0,
              offset <= rectangleBytes, bytes.count <= rectangleBytes - offset else {
            throw VNCError.protocolError("raw chunk outside the rectangle")
        }
        guard !bytes.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        bytes.withUnsafeBytes { source in
            guard let sourceBase = source.baseAddress else { return }
            var remainingBytes = bytes.count
            var sourceOffset = 0
            var pixelIndex = offset / Self.bytesPerPixel
            while remainingBytes > 0 {
                let row = pixelIndex / rect.width
                let column = pixelIndex % rect.width
                let pixelsInRow = min(rect.width - column, remainingBytes / Self.bytesPerPixel)
                let chunkBytes = pixelsInRow * Self.bytesPerPixel
                let destinationOffset = (rect.y + row) * rowBytes + (rect.x + column) * Self.bytesPerPixel
                storage.withUnsafeMutableBytes { destination in
                    destination.baseAddress?.advanced(by: destinationOffset)
                        .copyMemory(from: sourceBase.advanced(by: sourceOffset), byteCount: chunkBytes)
                }
                remainingBytes -= chunkBytes
                sourceOffset += chunkBytes
                pixelIndex += pixelsInRow
            }
        }
    }

    /// Applies a `CopyRect`: copies `source` (top-left in framebuffer coordinates) to
    /// `destination` (same width/height). Overlapping copies are safe (memmove
    /// semantics, rows visited in an order that never clobbers unread source rows).
    func copyRect(destination: VNCRect, source: VNCRect) throws {
        guard !destination.isEmpty, !source.isEmpty,
              destination.isContained(in: size), source.isContained(in: size),
              destination.width == source.width, destination.height == source.height else {
            throw VNCError.protocolError("CopyRect outside the framebuffer")
        }
        let copyBytes = destination.width * Self.bytesPerPixel
        lock.lock()
        defer { lock.unlock() }
        storage.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            let sourceStart = source.y * rowBytes + source.x * Self.bytesPerPixel
            let destinationStart = destination.y * rowBytes + destination.x * Self.bytesPerPixel
            if destination.y > source.y {
                for row in stride(from: destination.height - 1, through: 0, by: -1) {
                    base.advanced(by: destinationStart + row * rowBytes)
                        .copyMemory(from: base.advanced(by: sourceStart + row * rowBytes), byteCount: copyBytes)
                }
            } else {
                for row in 0..<destination.height {
                    base.advanced(by: destinationStart + row * rowBytes)
                        .copyMemory(from: base.advanced(by: sourceStart + row * rowBytes), byteCount: copyBytes)
                }
            }
        }
    }
}
