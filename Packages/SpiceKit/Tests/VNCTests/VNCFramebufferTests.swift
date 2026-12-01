import Foundation
import Testing
@testable import VNC

@Suite("VNCFramebuffer")
struct VNCFramebufferTests {
    private func makeFramebuffer(width: Int = 4, height: Int = 3) throws -> VNCFramebuffer {
        try VNCFramebuffer(width: width, height: height, maxDimension: 64, maxBytes: 1_048_576)
    }

    /// One BGRA pixel: red, green, blue, filler.
    private func pixel(red: UInt8, green: UInt8, blue: UInt8, filler: UInt8 = 0) -> [UInt8] {
        [blue, green, red, filler]
    }

    @Test("allocates a zeroed surface with the expected geometry")
    func allocation() throws {
        let framebuffer = try makeFramebuffer()
        #expect(framebuffer.width == 4)
        #expect(framebuffer.height == 3)
        #expect(framebuffer.rowBytes == 16)
        #expect(framebuffer.byteCount == 48)
        #expect(framebuffer.copyAllPixels() == Data(count: 48))
    }

    @Test("applies a raw rectangle in BGRA order")
    func rawRectangle() throws {
        let framebuffer = try makeFramebuffer()
        var pixels = Data()
        for row in 1...2 {
            for column in 1...2 {
                pixels.append(contentsOf: pixel(red: UInt8(10 * row), green: 20, blue: UInt8(30 + column)))
            }
        }
        try framebuffer.applyRaw(rect: VNCRect(x: 1, y: 1, width: 2, height: 2), pixels: pixels)
        #expect(framebuffer.pixelValue(atX: 1, y: 1) == 0x000A_141F)
        #expect(framebuffer.pixelValue(atX: 2, y: 2) == 0x0014_1420)
        #expect(framebuffer.pixelValue(atX: 0, y: 0) == 0)
        // The extracted rectangle is tightly packed rows of 2 pixels.
        let extracted = try #require(framebuffer.copyPixels(in: VNCRect(x: 1, y: 1, width: 2, height: 2)))
        #expect(extracted.count == 16)
        #expect([UInt8](extracted.prefix(4)) == pixel(red: 10, green: 20, blue: 31))
    }

    @Test("chunked raw application spans rows correctly")
    func rawChunks() throws {
        let framebuffer = try makeFramebuffer(width: 3, height: 2)
        let rect = VNCRect(x: 0, y: 0, width: 3, height: 2)
        // Six pixels: values 1...6; feed 4, 8, 8, 4 bytes to split rows and pixels.
        var pixels = Data()
        for value in 1...6 {
            pixels.append(contentsOf: pixel(red: UInt8(value), green: 0, blue: 0))
        }
        let chunks = [4, 8, 8, 4]
        var offset = 0
        for size in chunks {
            let start = pixels.startIndex + offset
            try framebuffer.applyRawChunk(rect: rect, offset: offset, bytes: Data(pixels[start..<(start + size)]))
            offset += size
        }
        #expect(framebuffer.pixelValue(atX: 0, y: 0) == 0x0001_0000)
        #expect(framebuffer.pixelValue(atX: 2, y: 0) == 0x0003_0000)
        #expect(framebuffer.pixelValue(atX: 0, y: 1) == 0x0004_0000)
        #expect(framebuffer.pixelValue(atX: 2, y: 1) == 0x0006_0000)
    }

    @Test("CopyRect overlap behaves like memmove")
    func copyRectOverlap() throws {
        let framebuffer = try makeFramebuffer(width: 4, height: 1)
        var row = Data()
        for value in 1...4 {
            row.append(contentsOf: pixel(red: UInt8(value), green: 0, blue: 0))
        }
        try framebuffer.applyRaw(rect: VNCRect(x: 0, y: 0, width: 4, height: 1), pixels: row)

        // Shift right by one: 1 1 2 3.
        try framebuffer.copyRect(
            destination: VNCRect(x: 1, y: 0, width: 3, height: 1),
            source: VNCRect(x: 0, y: 0, width: 3, height: 1)
        )
        #expect(framebuffer.pixelValue(atX: 0, y: 0) == 0x0001_0000)
        #expect(framebuffer.pixelValue(atX: 1, y: 0) == 0x0001_0000)
        #expect(framebuffer.pixelValue(atX: 2, y: 0) == 0x0002_0000)
        #expect(framebuffer.pixelValue(atX: 3, y: 0) == 0x0003_0000)

        // Shift left by one: 1 2 3 3.
        try framebuffer.copyRect(
            destination: VNCRect(x: 0, y: 0, width: 3, height: 1),
            source: VNCRect(x: 1, y: 0, width: 3, height: 1)
        )
        #expect(framebuffer.pixelValue(atX: 0, y: 0) == 0x0001_0000)
        #expect(framebuffer.pixelValue(atX: 1, y: 0) == 0x0002_0000)
        #expect(framebuffer.pixelValue(atX: 2, y: 0) == 0x0003_0000)
        #expect(framebuffer.pixelValue(atX: 3, y: 0) == 0x0003_0000)
    }

    @Test("out-of-bounds rectangles are rejected")
    func bounds() throws {
        let framebuffer = try makeFramebuffer()
        #expect(throws: VNCError.self) {
            try framebuffer.applyRaw(rect: VNCRect(x: 3, y: 0, width: 2, height: 1), pixels: Data(count: 8))
        }
        #expect(throws: VNCError.self) {
            try framebuffer.copyRect(
                destination: VNCRect(x: 0, y: 0, width: 2, height: 1),
                source: VNCRect(x: 3, y: 0, width: 2, height: 1)
            )
        }
        #expect(framebuffer.copyPixels(in: VNCRect(x: 3, y: 2, width: 2, height: 2)) == nil)
        #expect(framebuffer.pixelValue(atX: 4, y: 0) == nil)
        #expect(framebuffer.pixelValue(atX: -1, y: 0) == nil)
    }

    @Test("allocation limits are enforced")
    func allocationLimits() {
        #expect(throws: VNCError.self) {
            try VNCFramebuffer(width: 10, height: 10, maxDimension: 4, maxBytes: 1_000)
        }
        #expect(throws: VNCError.self) {
            try VNCFramebuffer(width: 10, height: 10, maxDimension: 64, maxBytes: 100)
        }
        #expect(throws: VNCError.self) {
            try VNCFramebuffer(width: 0, height: 10, maxDimension: 64, maxBytes: 1_000)
        }
    }

    @Test("empty rectangles are no-ops")
    func emptyRectangles() throws {
        let framebuffer = try makeFramebuffer()
        try framebuffer.applyRaw(rect: .empty, pixels: Data())
        #expect(framebuffer.copyPixels(in: .empty) == nil)
    }
}
